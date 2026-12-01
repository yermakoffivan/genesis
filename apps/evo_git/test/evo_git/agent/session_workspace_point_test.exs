defmodule EvoGit.Agent.SessionWorkspacePointTest do
  @moduledoc """
  The VCT-POINT contract of the interactive Assistant session surface:

  * `EvoGit.Agent.Session.update_assistant_workspace/2` — admission of `nil`, an
    existing absolute directory, or a RESOLVABLE `vct:` point, stored under its
    CANONICAL spelling, with the documented refusal vocabulary
    (`{:error, :vct_link_unresolvable}` for an unresolvable point,
    `{:error, :invalid_workspace}` for any other invalid shape,
    `{:error, :not_found}` for an absent sched-meta row);
  * `EvoGit.Agent.Session.send_message_with_workspace/4` — at `:awaiting_input`
    the workspace REPLACES the selection and starts an exchange; at `:running`
    the TAGGED identities (`{:vct_point, canonical}` vs `{:os_path, expanded}`)
    must match or the send is `{:error, :workspace_changed}` with NOTHING queued;
  * `EvoGit.AgentScheduler.SessionOpts.build/1` — a WORKSPACE point builds the
    WRITABLE workspace-run shape (no phylo node, the context node at the
    workspace's physical directory, the canonical `:workspace_point`/
    `:vct_point` plus the STRING-keyed `:workspace` map, `:persistent_state`
    forced `false`, no `:repo_less`), equivalently for every spelling of the
    one point, while a project point and a plain directory stay ordinary
    sessions;
  * the dashboard's end-to-end flow — a repo-less `EvoGit.Agents.SelfReflective`
    interactive session started with a point already selected, resumed by
    `send_message_with_workspace/4` and answering a second reply.

  ## Why `async: false`

  These cases necessarily touch the APP-GLOBAL VCT. `EvoGit.VCT.server/0`
  resolves the instance from the CALLING process' dictionary (else the
  registered singleton), and `update_assistant_workspace/2` runs INSIDE the
  session process — so the `:evogit_vct_server` test seam (which
  `EvoGit.VCTTest.Helpers.start_stack/2` can only install in the process that
  calls it) cannot reach it.

  The suite therefore uses the app-global `EvoGit.VCT` singleton: its
  `vct_links` rows in the app-global `EvoGit.Store` (the per-RUN `tasks.sqlite`
  pinned by `config/test.exs`), the `<data_dir>/vct` tree it materializes, and
  the `"vct"` broadcasts on the app-global `EvoGit.PubSub`.
  Every test mints a per-test-UNIQUE point slug
  (`System.unique_integer([:positive])`) and forgets its links in `on_exit`, and
  every agent id is per-test unique, so the app-global
  `:evogit_sched_meta`/`:evogit_agent_summary` rows are production-shaped and
  private to one test.

  ## Harness

  The session is started DIRECTLY (no scheduler dispatch) from a repo-less
  `dispatch_ctx`, exactly like `session_test.exs`, with the dispatch spec AND
  the sched-meta row both carrying `agent_module:
  EvoGit.Agents.SelfReflective` (the `{:update_assistant_workspace, …}` /
  `{:workspace_input, …}` arms match only that module).
  The LLM is a scripted engine seam that derives its progress from
  `context.messages`, never from process state: the seam runs in a FRESH worker
  per exchange, so a `Process.get/put` counter would replay the first reply.
  """

  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  # The shared host's scheduling swings several-fold under parallel load, so
  # every awaited event in this module shares this ONE budget. It only absorbs
  # that latency: each helper returns as soon as it observes the event, and an
  # event that never arrives still FAILS.
  @await_budget_ms 30_000

  alias EvoGit.Agent.Session
  alias EvoGit.AgentScheduler.ControlPlane
  alias EvoGit.AgentScheduler.Store, as: SchedStore

  setup %{tmp_dir: tmp_dir} do
    unique = System.unique_integer([:positive])
    # A disjoint id band from `session_test.exs`: both write the SAME app-global
    # summary table, so two modules must never share an id.
    agent_id = 9_940_000 + unique

    member = Path.join(tmp_dir, "member-#{unique}")
    File.mkdir_p!(member)

    # The REAL app-global VCT: a project link for the member directory, then a
    # workspace point grouping it. The workspace point is the fixture's
    # canonical selection and resolves through `EvoGit.VCT.executable_location/1`
    # (its physical directory is materialized inside the run's `<data_dir>/vct`).
    {:ok, member_link} =
      EvoGit.VCT.ensure_link("vct:///projects/session-ws-member-#{unique}", member)

    {:ok, workspace} =
      EvoGit.VCT.create_workspace("session-ws-#{unique}", [%{point: member_link.point}])

    :ok = SchedStore.put_agent_state(agent_id, agent_state())
    :ok = SchedStore.put_sched_meta(agent_id, sched_meta(agent_id))

    on_exit(fn ->
      # Best effort: forgetting a link never touches the directory it names.
      EvoGit.VCT.forget(workspace.point)
      EvoGit.VCT.forget(member_link.point)
      ControlPlane.drain_messages(agent_id)
      SchedStore.delete_agent_state(agent_id)
      SchedStore.delete_sched_meta(agent_id)
      SchedStore.clear_cancel_requested(agent_id)
    end)

    %{agent_id: agent_id, unique: unique, member: member, workspace: workspace}
  end

  describe "update_assistant_workspace/2 — VCT point admission" do
    test "stores a resolvable point under its CANONICAL spelling",
         %{agent_id: id, tmp_dir: tmp_dir, workspace: workspace} do
      pid = start_idle_session(id, tmp_dir)

      canonical = workspace.point
      spelling = canonical <> "/"

      # The caller's spelling is a DIFFERENT string that denotes the same point.
      assert {:ok, ^canonical} = EvoGit.VCT.Path.canonical(spelling)
      refute spelling == canonical

      assert :ok = Session.update_assistant_workspace(pid, %{path: spelling, node: node()})

      {:ok, meta} = SchedStore.get_sched_meta(id)
      assert meta.spec.opts[:assistant_workspace] == %{path: canonical, node: node()}

      # The injected selection message names the POINT (the identity), never the
      # caller's spelling of it.
      history = transcript_text(Session.history(pid))
      assert history =~ "Authoritative selected project: #{canonical}."
      refute history =~ spelling
    end

    test "refuses an UNRESOLVABLE point with :vct_link_unresolvable (not :invalid_workspace)",
         %{agent_id: id, tmp_dir: tmp_dir, unique: unique} do
      pid = start_idle_session(id, tmp_dir)

      for point <- ["vct:///workspaces/nope-#{unique}", "vct:garbage"] do
        result = Session.update_assistant_workspace(pid, %{path: point, node: node()})
        assert result == {:error, :vct_link_unresolvable}
        refute result == {:error, :invalid_workspace}
      end

      # A refused selection is not stored.
      {:ok, meta} = SchedStore.get_sched_meta(id)
      assert meta.spec.opts[:assistant_workspace] == nil
    end

    test "refuses a selection owned by a FOREIGN node with :invalid_workspace",
         %{agent_id: id, tmp_dir: tmp_dir, member: member, workspace: workspace} do
      pid = start_idle_session(id, tmp_dir)

      for path <- [member, workspace.point] do
        assert {:error, :invalid_workspace} =
                 Session.update_assistant_workspace(pid, %{path: path, node: :other@host})
      end

      {:ok, meta} = SchedStore.get_sched_meta(id)
      assert meta.spec.opts[:assistant_workspace] == nil
    end

    test "refuses when the sched-meta row is gone with :not_found",
         %{agent_id: id, tmp_dir: tmp_dir, workspace: workspace} do
      pid = start_idle_session(id, tmp_dir)

      # The session is still a live `:awaiting_input` interactive session; only
      # its registration row is gone (a reaped/nonexistent agent).
      assert :ok = SchedStore.delete_sched_meta(id)

      assert {:error, :not_found} =
               Session.update_assistant_workspace(pid, %{path: workspace.point, node: node()})
    end

    test "keeps the legacy shapes: nil is idempotent, an OS path stays unchanged",
         %{agent_id: id, tmp_dir: tmp_dir, member: member, workspace: workspace} do
      pid = start_idle_session(id, tmp_dir)
      canonical = workspace.point

      # An OS path REPLACES a point selection and is NOT canonicalized.
      assert :ok = Session.update_assistant_workspace(pid, %{path: canonical, node: node()})
      {:ok, selected} = SchedStore.get_sched_meta(id)
      assert selected.spec.opts[:assistant_workspace] == %{path: canonical, node: node()}

      assert :ok = Session.update_assistant_workspace(pid, %{path: member, node: node()})
      {:ok, replaced} = SchedStore.get_sched_meta(id)
      assert replaced.spec.opts[:assistant_workspace] == %{path: member, node: node()}

      # …and it is recorded as the selected project in the transcript.
      history = transcript_text(Session.history(pid))
      assert history =~ "Authoritative selected project: #{member}."

      # `nil` twice: admitted both times, stored as `nil`, idempotent.
      assert :ok = Session.update_assistant_workspace(pid, nil)
      assert :ok = Session.update_assistant_workspace(pid, nil)
      {:ok, cleared} = SchedStore.get_sched_meta(id)
      assert cleared.spec.opts[:assistant_workspace] == nil
      assert transcript_text(Session.history(pid)) =~ "Authoritative selected project: none"

      # An existing absolute DIRECTORY twice: unchanged both times.
      assert :ok = Session.update_assistant_workspace(pid, %{path: member, node: node()})
      assert :ok = Session.update_assistant_workspace(pid, %{path: member, node: node()})
      {:ok, stable} = SchedStore.get_sched_meta(id)
      assert stable.spec.opts[:assistant_workspace] == %{path: member, node: node()}

      # A relative path is never a workspace.
      assert {:error, :invalid_workspace} =
               Session.update_assistant_workspace(pid, %{path: "relative"})
    end
  end

  describe "SessionOpts.build/1 — a workspace point opens a writable workspace session" do
    test "builds the writable workspace shape for every spelling of the point",
         %{workspace: workspace} do
      # A WORKSPACE point is a WORKSPACE RUN: the session works one level above
      # its member repositories, so it builds the SAME writable shape a one-shot
      # workspace run uses — the context node at the workspace's PHYSICAL
      # directory, no phylo node, and the workspace facts in the spec opts.
      canonical = workspace.point
      {:ok, workspace_path} = EvoGit.VCT.physical_path(canonical)

      # Both spellings of the ONE point build an identical spec: the canonical
      # point (and the trailing-slash form that denotes it) is what the built
      # spec carries, never the caller's spelling.
      for spelling <- [canonical, canonical <> "/"] do
        assert {:ok, %EvoGit.AgentSpec{} = spec} =
                 EvoGit.AgentScheduler.SessionOpts.build(
                   agent_module: EvoGit.Agents.SelfReflective,
                   objective: "workspace session",
                   path: spelling,
                   node_path: "./"
                 )

        assert spec.phylo_node == nil
        assert spec.context_node.repo == workspace_path

        assert spec.opts[:workspace_point] == canonical
        assert spec.opts[:vct_point] == canonical

        workspace_map = spec.opts[:workspace]
        assert is_map(workspace_map)
        assert workspace_map["point"] == canonical
        # STRING-keyed throughout, so the map is JSON-safe.
        assert Enum.all?(Map.keys(workspace_map), &is_binary/1)
        assert is_list(workspace_map["members"])
        assert workspace_map["members"] != []

        # Persistence is FORCED off: a workspace run owns one worktree per
        # member, so it has no single restorable run.
        assert spec.opts[:persistent_state] == false

        # The writable (not the repo-less) workspace arm: no `:repo_less` key
        # is installed on the spec.
        refute Keyword.has_key?(spec.opts, :repo_less)
      end
    end

    test "forces persistent_state off even when explicitly requested",
         %{workspace: workspace} do
      canonical = workspace.point
      {:ok, workspace_path} = EvoGit.VCT.physical_path(canonical)

      assert {:ok, %EvoGit.AgentSpec{} = spec} =
               EvoGit.AgentScheduler.SessionOpts.build(
                 agent_module: EvoGit.Agents.SelfReflective,
                 objective: "workspace session, durable?",
                 path: canonical,
                 node_path: "./",
                 persistent_state: true
               )

      assert spec.opts[:persistent_state] == false
      assert spec.phylo_node == nil
      assert spec.context_node.repo == workspace_path
      assert spec.opts[:workspace_point] == canonical
      assert spec.opts[:vct_point] == canonical
      assert spec.opts[:workspace]["point"] == canonical
      refute Keyword.has_key?(spec.opts, :repo_less)
    end

    test "a project point and a plain directory still open an ordinary session",
         %{unique: unique, member: member} do
      # A PROJECT point for that member's repository opens an ordinary repo
      # session, so the workspace shape above is workspace-specific.
      assert {:ok, %EvoGit.AgentSpec{}} =
               EvoGit.AgentScheduler.SessionOpts.build(
                 agent_module: EvoGit.Agents.SelfReflective,
                 objective: "project session",
                 path: "vct:///projects/session-ws-member-#{unique}",
                 node_path: "./",
                 repo_less: true
               )

      # And the member directory itself (a plain OS path) stays admissible.
      assert {:ok, %EvoGit.AgentSpec{}} =
               EvoGit.AgentScheduler.SessionOpts.build(
                 agent_module: EvoGit.Agents.SelfReflective,
                 objective: "plain session",
                 path: member,
                 node_path: "./",
                 repo_less: true
               )
    end
  end

  describe "send_message_with_workspace/4 — tagged identity at :running" do
    test "accepts the SAME point in another spelling and queues the message",
         %{agent_id: id, tmp_dir: tmp_dir, workspace: workspace} do
      canonical = workspace.point

      {:ok, pid, _ref} =
        start_assistant_session(
          id,
          tmp_dir,
          %{path: canonical, node: node()},
          blocking_first_reply_llm_call(self())
        )

      assert_receive {:llm_blocked, worker}, 5_000

      assert :ok =
               Session.send_message_with_workspace(
                 pid,
                 "same point, other spelling",
                 :queue,
                 %{path: canonical <> "/", node: node()}
               )

      # Queued, and NOT consumed: the peek happens while the worker is parked.
      assert ControlPlane.pending_messages(id) == ["same point, other spelling"]

      send(worker, :release)
      assert {:ok, %{phase: :awaiting_input}} = wait_phase(pid, :awaiting_input)
    end

    test "refuses a DIFFERENT point and queues nothing",
         %{agent_id: id, tmp_dir: tmp_dir, unique: unique, workspace: workspace} do
      canonical = workspace.point

      {:ok, pid, _ref} =
        start_assistant_session(
          id,
          tmp_dir,
          %{path: canonical, node: node()},
          blocking_first_reply_llm_call(self())
        )

      assert_receive {:llm_blocked, worker}, 5_000

      assert {:error, :workspace_changed} =
               Session.send_message_with_workspace(
                 pid,
                 "rejected point message",
                 :queue,
                 %{path: "vct:///workspaces/other-#{unique}", node: node()}
               )

      assert ControlPlane.pending_messages(id) == []

      send(worker, :release)
      assert {:ok, %{phase: :awaiting_input}} = wait_phase(pid, :awaiting_input)

      # The rejected message never reached the conversation, and the stored
      # selection is untouched.
      refute transcript_text(Session.history(pid)) =~ "rejected point message"
      {:ok, meta} = SchedStore.get_sched_meta(id)

      assert meta.spec.opts[:assistant_workspace] == %{path: canonical, node: node()}
    end

    test "refuses the OS PATH of the selected project (a point is not the path)",
         %{agent_id: id, tmp_dir: tmp_dir, member: member, workspace: workspace} do
      canonical = workspace.point

      {:ok, pid, _ref} =
        start_assistant_session(
          id,
          tmp_dir,
          %{path: canonical, node: node()},
          blocking_first_reply_llm_call(self())
        )

      assert_receive {:llm_blocked, worker}, 5_000

      assert {:error, :workspace_changed} =
               Session.send_message_with_workspace(
                 pid,
                 "rejected path message",
                 :queue,
                 %{path: member, node: node()}
               )

      assert ControlPlane.pending_messages(id) == []

      send(worker, :release)
      assert {:ok, %{phase: :awaiting_input}} = wait_phase(pid, :awaiting_input)
      refute transcript_text(Session.history(pid)) =~ "rejected path message"
    end
  end

  describe "dashboard end-to-end flow" do
    test "a workspace-tagged send resumes an idle assistant on the selected point",
         %{agent_id: id, tmp_dir: tmp_dir, workspace: workspace} do
      canonical = workspace.point

      {:ok, pid, _ref} =
        start_assistant_session(
          id,
          tmp_dir,
          %{path: canonical, node: node()},
          derived_reply_llm_call()
        )

      # The FIRST exchange yields the session into `:awaiting_input`.
      assert {:ok, %{phase: :awaiting_input}} = wait_phase(pid, :awaiting_input)
      assert transcript_text(Session.history(pid)) =~ "first reply"

      # The dashboard's entry point: NOT refused with `:invalid_workspace` or
      # `:workspace_changed` (the send carries the same selected point).
      assert :ok =
               Session.send_message_with_workspace(
                 pid,
                 "second question",
                 :queue,
                 %{path: canonical, node: node()}
               )

      # The resumed exchange answers (the phase is ALREADY `:awaiting_input`, so
      # the awaited event is the second reply itself).
      assert wait_until(fn -> transcript_text(Session.history(pid)) =~ "second reply" end)

      assert {:ok, %{phase: :awaiting_input}} = Session.inspect(pid)

      history = transcript_text(Session.history(pid))
      assert history =~ "second question"
      assert history =~ canonical
    end
  end

  # ---------------------------------------------------------------------------
  # dispatch context / session lifecycle
  # ---------------------------------------------------------------------------

  # The re-selection refusals fire in `:running` while the worker is parked, so
  # every case starts from the REAL running phase.
  defp start_assistant_session(agent_id, tmp_dir, workspace, llm_call) do
    ctx = dispatch_ctx(agent_id, tmp_dir, llm_call: llm_call)

    # The `%State{agent_module: EvoGit.Agents.SelfReflective}` match is what
    # admits the workspace arms, and `update_workspace/2` rewrites exactly this
    # sched-meta spec.
    spec = %{
      ctx[:spec]
      | agent_module: EvoGit.Agents.SelfReflective,
        opts: Keyword.put(ctx[:spec].opts, :assistant_workspace, workspace)
    }

    {:ok, meta} = SchedStore.get_sched_meta(agent_id)
    SchedStore.put_sched_meta(agent_id, %{meta | spec: spec})
    ctx = Keyword.put(ctx, :spec, spec)

    start_session(ctx)
  end

  # An `:awaiting_input` interactive session: the search stops the current turn,
  # which is the ONLY idle transition reachable without a yield.
  defp start_idle_session(agent_id, tmp_dir) do
    {:ok, pid, _ref} =
      start_assistant_session(agent_id, tmp_dir, nil, blocking_first_reply_llm_call(self()))

    assert_receive {:llm_blocked, worker}, 5_000

    assert :ok = Session.stop_current_turn(pid)
    assert {:ok, %{phase: :awaiting_input}} = wait_phase(pid, :awaiting_input)

    # Harmless when the stop already killed the worker (the normal path); a
    # no-op release keeps a refused stop from wedging the session.
    send(worker, :release)
    pid
  end

  defp dispatch_ctx(agent_id, tmp_dir, exchange_opts) do
    spec = %EvoGit.AgentSpec{
      context_node: %EvoGit.Core.ContextNode{path: "./", repo: "[system]"},
      phylo_node: nil,
      agent_module: EvoGit.Agents.SelfReflective,
      objective: "session workspace point objective",
      opts: [repo_less: true, task_tmpdir: tmp_dir]
    }

    meta = %EvoGit.AgentScheduler.SchedMeta{
      id: agent_id,
      depth: 0,
      spec: spec,
      task_id: "task-#{agent_id}"
    }

    [
      agent_id: agent_id,
      depth: 0,
      repo_root: tmp_dir,
      repo_id: "primary",
      worktree_path: Path.join(tmp_dir, "worker"),
      retries: 0,
      spec: spec,
      meta: meta,
      repo_less: true,
      repo_less_repo_path: tmp_dir,
      session_mode: :interactive,
      exchange_opts: exchange_opts
    ]
  end

  # The pre-installed scheduler SUMMARY row the session reads its identity/model
  # fields from, and the row `ControlPlane.append_message/2` requires. A missing
  # row makes the session finalize with `{:error, :not_registered}`.
  defp agent_state do
    %EvoGit.AgentScheduler.AgentState{
      context_node: %EvoGit.Core.ContextNode{path: "./", repo: "[system]"},
      objective: "registration objective sentinel",
      parent_id: nil,
      archive: false,
      llm_model: nil,
      model_id: "session-test",
      max_turns: 128,
      max_retries: 3,
      max_depth: nil,
      repo_id: "primary",
      llm_context_window: 200_000
    }
  end

  # The registration metadata the completion path reads for the agent's spec.
  # `from` is a REAL `GenServer.from/0` shape whose reply lands in the test
  # process: these sessions are started DIRECTLY (no scheduler dispatch).
  defp sched_meta(agent_id) do
    %EvoGit.AgentScheduler.SchedMeta{
      id: agent_id,
      depth: 0,
      task_id: "task-#{agent_id}",
      from: {self(), make_ref()},
      spec: %EvoGit.AgentSpec{
        context_node: %EvoGit.Core.ContextNode{path: "./", repo: "[system]"},
        phylo_node: nil,
        agent_module: EvoGit.Agents.SelfReflective,
        objective: "session workspace point objective",
        opts: [repo_less: true]
      }
    }
  end

  defp start_session(ctx) do
    {:ok, pid} = Session.start_link(ctx)

    # The session is UNLINKED so a killed session cannot take the test down; the
    # monitor keeps its exit observable.
    Process.unlink(pid)
    ref = Process.monitor(pid)

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    {:ok, pid, ref}
  end

  # ---------------------------------------------------------------------------
  # Scripted LLM seams (passed through `dispatch_ctx[:exchange_opts]`)
  #
  # Progress is derived from `context.messages`, NEVER from process state: the
  # seam runs in a FRESH worker per exchange, so a `Process.get/put` counter
  # would replay the first reply on every resume.
  # ---------------------------------------------------------------------------

  defp blocking_first_reply_llm_call(test_pid) do
    fn context, _tools, _params, _agent_id, _retries ->
      if assistant_turns(context.messages) == 0 do
        send(test_pid, {:llm_blocked, self()})

        receive do
          :release -> :ok
        after
          10_000 -> :ok
        end
      end

      text = if assistant_turns(context.messages) == 0, do: "first reply", else: "second reply"
      {:implicit_completion, response(context, text), text}
    end
  end

  defp derived_reply_llm_call do
    fn context, _tools, _params, _agent_id, _retries ->
      text = if assistant_turns(context.messages) == 0, do: "first reply", else: "second reply"
      {:implicit_completion, response(context, text), text}
    end
  end

  defp assistant_turns(messages) do
    Enum.count(messages, &(&1.role == :assistant))
  end

  defp response(context, text) do
    message = %ReqLLM.Message{
      role: :assistant,
      content: [ReqLLM.Message.ContentPart.text(text)],
      tool_calls: nil
    }

    %ReqLLM.Response{
      id: "session-workspace-point-response",
      model: "test:model",
      # The engine advances the conversation from the response's own context.
      context: ReqLLM.Context.append(context, message),
      message: message,
      usage: %{input_tokens: 100, output_tokens: 20, total_tokens: 120}
    }
  end

  # ---------------------------------------------------------------------------
  # Event-driven waits (a fixed sleep is never the assertion)
  # ---------------------------------------------------------------------------

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp wait_until(fun, timeout \\ @await_budget_ms) do
    do_wait_until(fun, deadline(timeout))
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        true

      remaining(deadline) > 0 ->
        Process.sleep(10)
        do_wait_until(fun, deadline)

      true ->
        false
    end
  end

  # Bounded poll of a phase the exchange worker produces; the budget only
  # absorbs scheduling latency, and a phase that never arrives still fails the
  # caller's own assertion.
  defp wait_phase(pid, target, timeout \\ @await_budget_ms) do
    wait_phase_until(pid, target, deadline(timeout))
  end

  defp wait_phase_until(pid, target, deadline) do
    case Session.inspect(pid) do
      {:ok, %{phase: ^target}} = result ->
        result

      _ ->
        if remaining(deadline) > 0 do
          Process.sleep(10)
          wait_phase_until(pid, target, deadline)
        else
          Session.inspect(pid)
        end
    end
  end

  defp transcript_text(messages) do
    Enum.map_join(messages, "\n", fn message ->
      Enum.map_join(message.content, "", fn part -> Map.get(part, :text) || "" end)
    end)
  end
end
