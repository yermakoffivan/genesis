defmodule EvoGit.WorkspaceTaskPersistenceTest do
  @moduledoc """
  End-to-end PIN of a COMPLETED workspace task as the TASK REGISTRY persists it,
  plus the review read path the dashboard wave consumes.

  Unlike `runtime/workspace_e2e_test.exs` (which drives
  `EvoGit.Runtime.Workspace.run/2` directly), every run here goes through the
  REAL task pipeline:

      EvoGit.TaskRegistry.start_task/2
        -> admission (`RuntimeOpts.admit_task_path/1`)
        -> TaskRegistry.TaskExecutor.execute_task/4
        -> EvoGit.Runtime.Workspace / Runtime.WorkspaceSession
        -> EvoGit.AgentScheduler dispatch (one real worktree per member)
        -> the wrapper result written back into the task ROW.

  Only the LLM is scripted, through the `:agent_exchange_llm_call` app-env seam
  (it runs in the exchange worker, so it sees the member worktrees through the
  process dictionary and writes ONE file into the PRIMARY member's worktree —
  leaving every other member UNCHANGED).

  Pinned here:

    * the STORED row is `:completed`, `result["repos"]` is keyed by member id
      with `commit_sha`/`branch_name`/`base_sha` per member (the unchanged
      member keeps a nil branch), the top-level `commit_sha`/`branch_name`
      mirror the PRIMARY member, and `result["vct"]` names the workspace's own
      context commit;
    * the reported branches exist in the member repositories;
    * `EvoGit.TaskCommitGraph.member_entries/1` projects one entry per member
      from the STORED row (right repo paths, right changed flags);
    * `EvoGit.Review.merge_branch/2,3` merges ONE member's branch inside that
      member's repository and leaves the other member untouched;
    * an INTERACTIVE workspace session leaves NO durable `agent_state` row and
      its task row is non-pausable (`{:error, :not_pausable}`).

  ## Why `async: false`

  Named forcing globals: the app-env `:agent_exchange_llm_call` seam (read at
  call time by every exchange worker in the BEAM), the app-global
  `EvoGit.AgentScheduler`'s `model_profiles`/`llm_model` (installed and restored
  here), and the app-global `EvoGit.VCT` link table plus the `<data_dir>/vct`
  tree the workspace materializes into. Task rows themselves live in this
  module's ISOLATED store/registry (`EvoGit.TaskRegistryCase`), and the VCT
  process-dictionary pin is DROPPED in `setup/1` so admission (which runs in the
  registry GenServer) and the run (which runs in a plain wrapper process) both
  read the SAME app-global VCT.

  Fixtures are ALWAYS under `System.tmp_dir!()` (never inside the checkout) and
  every link created here is forgotten in `on_exit`.
  """

  use EvoGit.TaskRegistryCase, async: false

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.SessionOpts
  alias EvoGit.Review
  alias EvoGit.TaskCommitGraph
  alias EvoGit.TaskRegistry

  @moduletag timeout: 240_000

  @llm_seam :agent_exchange_llm_call

  # The awaited events are real scheduling/git events; the budget only absorbs
  # host latency under parallel load.
  @receive_timeout 60_000

  setup do
    # See the moduledoc: admission runs in the registry GenServer, which cannot
    # see this process' `:evogit_vct_server` pin. Dropping it makes BOTH sides
    # read the app-global `EvoGit.VCT` — one link table, one fixture.
    Process.delete(:evogit_vct_server)

    scheduler = Process.whereis(EvoGit.AgentScheduler)
    assert is_pid(scheduler)

    original_profiles = GenServer.call(scheduler, {:get_config, :model_profiles})
    original_model = GenServer.call(scheduler, {:get_config, :llm_model})
    original_llm = Application.get_env(:evo_git, @llm_seam)

    assert :ok =
             GenServer.call(
               scheduler,
               {:update_config,
                [
                  model_profiles: [%{id: "default", model: "test:model", concurrency: 1}],
                  llm_model: "test:model"
                ]}
             )

    on_exit(fn ->
      restore_env(@llm_seam, original_llm)
      GenServer.call(scheduler, {:update_config, [model_profiles: original_profiles]})

      if original_model != nil do
        GenServer.call(scheduler, {:update_config, [llm_model: original_model]})
      end
    end)

    :ok
  end

  describe "a PERSISTED completed workspace task row" do
    test "result, member branches and the review read path" do
      %{entry: entry, point: point, member_ids: member_ids, bases: bases} =
        workspace_fixture!("persist", 2)

      primary_id = primary_member_id(entry)
      test_pid = self()

      # The seam writes ONLY into the primary member's worktree, so the other
      # member legitimately records no change (nil branch in the report).
      Application.put_env(:evo_git, @llm_seam, fn context, _tools, _params, _agent_id, _retries ->
        worktrees = Process.get(:member_worktrees) || %{}
        primary_worktree = Map.get(worktrees, primary_id)

        if is_binary(primary_worktree) do
          File.write!(Path.join(primary_worktree, "work.txt"), "work by #{primary_id}\n")
        end

        send(test_pid, {:seam, %{members: map_size(worktrees), primary: primary_worktree}})

        text = "workspace done"
        {:implicit_completion, llm_response(context, text), text}
      end)

      # --- the REAL task pipeline --------------------------------------------
      assert {:ok, %{id: task_id, status: :running}} =
               TaskRegistry.start_task(:evolve, path: point, objective: "improve #{point}")

      assert_receive {:seam, %{members: 2, primary: primary_worktree}}, @receive_timeout
      assert is_binary(primary_worktree)

      stored = await_terminal!(task_id)

      # --- the persisted row -------------------------------------------------
      assert stored.status == :completed
      assert stored.type == :evolve

      {:ok, report} = stored.result

      # `"repos"` stays STRING-keyed on decode (nested maps are not atomized);
      # the known top-level fields are atom keys. Both spellings are exercised.
      repos = report["repos"]
      assert is_map(repos)
      assert Map.keys(repos) |> Enum.sort() == Enum.sort(member_ids)

      for member <- entry.members do
        member_report = Map.fetch!(repos, member.id)
        base = Map.fetch!(bases, member.id)

        assert %{"commit_sha" => commit_sha, "branch_name" => branch_name, "base_sha" => base_sha} =
                 member_report

        assert base_sha == base

        if member.id == primary_id do
          # The changed member: a real commit on the shared branch, inside ITS
          # repository.
          assert is_binary(commit_sha)
          assert commit_sha != base
          assert is_binary(branch_name)

          assert {:ok, ^commit_sha} = Git.rev_parse(member.path, branch_name)
        else
          # The unchanged member records its base and NO branch.
          assert commit_sha == base
          assert branch_name == nil
        end
      end

      primary_report = Map.fetch!(repos, primary_id)

      # Top level mirrors the PRIMARY member.
      assert report[:commit_sha] == primary_report["commit_sha"]
      assert report[:branch_name] == primary_report["branch_name"]

      # The workspace's own context commit names the workspace point.
      assert %{"point" => ^point, "commit_sha" => vct_sha} = report["vct"]
      assert is_binary(vct_sha)

      # --- the review read path the dashboard wave uses ----------------------
      entries = TaskCommitGraph.member_entries(stored)
      assert Enum.map(entries, & &1.member_id) == Enum.map(entry.members, & &1.id)

      for member_entry <- entries do
        member = Enum.find(entry.members, &(&1.id == member_entry.member_id))
        assert member_entry.repo_path == member.path
        assert member_entry.role == member.role
        assert member_entry.repo_present?
      end

      primary_entry = Enum.find(entries, &(&1.member_id == primary_id))
      other_entry = Enum.find(entries, &(&1.member_id != primary_id))

      assert primary_entry.changed?
      assert primary_entry.branch_name == primary_report["branch_name"]
      assert primary_entry.commit_sha == primary_report["commit_sha"]
      assert primary_entry.base_sha == Map.fetch!(bases, primary_id)

      refute other_entry.changed?
      assert other_entry.branch_name == nil
      assert other_entry.commit_sha == Map.fetch!(bases, other_entry.member_id)

      # --- merging ONE member's branch touches ONLY that member --------------
      assert {:ok, target} = Git.current_branch(primary_entry.repo_path)

      assert {:ok, merged_sha} =
               Review.merge_branch(primary_entry.repo_path, primary_entry.branch_name, target)

      assert merged_sha == primary_entry.commit_sha
      assert {:ok, ^merged_sha} = Git.rev_parse(primary_entry.repo_path)

      other_base = Map.fetch!(bases, other_entry.member_id)
      assert {:ok, ^other_base} = Git.rev_parse(other_entry.repo_path)

      # The other member's own shared branch still points at its untouched base.
      assert {:ok, ^other_base} =
               Git.rev_parse(other_entry.repo_path, primary_report["branch_name"])
    end
  end

  describe "the INTERACTIVE workspace session" do
    test "leaves NO AgentState row and its task row is non-pausable" do
      %{entry: entry, point: point} = workspace_fixture!("interactive-persist", 1)
      primary_id = primary_member_id(entry)

      Application.put_env(:evo_git, @llm_seam, fn context, _tools, _params, _agent_id, _retries ->
        worktrees = Process.get(:member_worktrees) || %{}

        if path = Map.get(worktrees, primary_id) do
          File.write!(Path.join(path, "interactive-work.txt"), "work\n")
        end

        text = "workspace session done"
        {:implicit_completion, llm_response(context, text), text}
      end)

      assert {:ok, %{id: task_id, status: :running}} =
               TaskRegistry.start_task(:evolve,
                 path: point,
                 objective: "chat about #{point}",
                 session_mode: "interactive"
               )

      idle = await_idle_session!(task_id)
      assert idle.task_id == task_id
      assert is_integer(idle.agent_id)

      # A workspace session forces `persistent_state: false`: no durable row.
      assert EvoGit.AgentState.load(task_id, idle.agent_id) == {:error, :not_found}

      # A workspace run owns one worktree per member and no single run to
      # freeze, so the task row is non-pausable — also while it is INTERACTIVE.
      assert {:error, :not_pausable} = TaskRegistry.pause_task(task_id)

      assert :ok = EvoGit.AgentScheduler.close_session(idle.agent_id)

      stored = await_terminal!(task_id)
      assert stored.status == :completed

      # Still no durable agent-state row after the session closed.
      assert EvoGit.AgentState.load(task_id, idle.agent_id) == {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp unique, do: System.unique_integer([:positive])

  defp scratch_dir!(label) do
    dir = Path.join(System.tmp_dir!(), "evogit_ws_persist_#{label}_#{unique()}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # One REAL member repository with an initial commit.
  defp init_member!(tmp, slug, index) do
    path = Path.join(tmp, "member-#{index}-#{slug}")
    File.mkdir_p!(path)
    assert {:ok, _} = Git.init(path)
    File.write!(Path.join(path, "README.md"), "# member #{index}\n")
    assert {:ok, _} = Git.add(path, "README.md")
    assert {:ok, _} = Git.commit(path, "initial")
    %{path: path, sha: rev_parse!(path)}
  end

  # The member as a LINKED `vct:///projects/<slug>` point, forgotten afterwards.
  defp project_link!(slug, index, path) do
    point = "vct:///projects/ws-persist-#{slug}-#{index}"
    assert {:ok, link} = EvoGit.VCT.ensure_link(point, path)
    on_exit(fn -> EvoGit.VCT.forget(link.point) end)
    link.point
  end

  # A real workspace point with `member_count` REAL member repositories, EVERY
  # member linked as a project point (an unlinked member resolves to `:missing`
  # and admission refuses the run), the workspace's own committable CONTEXT.md
  # and the per-member BASE map captured BEFORE any agent runs.
  defp workspace_fixture!(label, member_count) do
    tmp = scratch_dir!(label)
    slug = "#{label}-#{unique()}"

    members =
      for index <- 1..member_count do
        member = init_member!(tmp, slug, index)
        Map.put(member, :link, project_link!(slug, index, member.path))
      end

    assert {:ok, workspace_link} =
             EvoGit.VCT.create_workspace(
               "Persistence #{slug} workspace",
               Enum.map(members, fn member -> %{point: member.link} end)
             )

    on_exit(fn -> EvoGit.VCT.forget(workspace_link.point) end)

    point = workspace_link.point
    assert EvoGit.Core.Workspace.point?(point)

    assert {:ok, entry} = EvoGit.VCT.workspace_entries(point, [])
    assert length(entry.members) == member_count

    member_ids = Enum.map(entry.members, & &1.id)
    assert Enum.uniq(member_ids) == member_ids
    assert File.dir?(entry.path)

    # The ONE auditable artifact a workspace run commits in the VCT root.
    File.write!(Path.join(entry.path, "CONTEXT.md"), "# #{slug} workspace\n")

    bases = Map.new(entry.members, fn member -> {member.id, rev_parse!(member.path)} end)

    %{slug: slug, entry: entry, point: point, member_ids: member_ids, bases: bases}
  end

  defp primary_member_id(entry) do
    case Enum.find(entry.members, &(&1.role == "primary")) do
      %{id: id} -> id
      nil -> entry.members |> List.first() |> Map.fetch!(:id)
    end
  end

  defp rev_parse!(path) do
    assert {:ok, sha} = Git.rev_parse(path)
    sha
  end

  # ---------------------------------------------------------------------------
  # Bounded waits
  # ---------------------------------------------------------------------------

  # The stored row is terminal (completed/failed/cancelled) or the wait flunks
  # with the LAST observed status, so a failure names itself instead of hanging.
  defp await_terminal!(task_id) do
    wait_until(
      fn ->
        case TaskRegistry.get_task(task_id) do
          %{status: status} when status in [:completed, :failed, :cancelled] -> true
          _pending -> false
        end
      end,
      @receive_timeout
    )

    TaskRegistry.get_task(task_id)
  end

  # The `:awaiting_input` mirror entry of THIS task's interactive session.
  defp await_idle_session!(task_id) do
    wait_until(fn -> idle_session(task_id) != nil end, @receive_timeout)
    idle_session(task_id)
  end

  defp idle_session(task_id) do
    Enum.find(SessionOpts.idle_sessions(), &(&1.task_id == task_id))
  end

  defp wait_until(fun, timeout) do
    do_wait_until(fun, System.monotonic_time(:millisecond) + timeout, timeout, 1)
  end

  defp do_wait_until(fun, deadline, original_timeout, interval) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("condition not met within #{original_timeout}ms")

      true ->
        beat = min(interval, 15)
        Process.sleep(beat)
        do_wait_until(fun, deadline, original_timeout, beat * 2)
    end
  end

  # ---------------------------------------------------------------------------
  # Scripted LLM seam
  # ---------------------------------------------------------------------------

  defp llm_response(context, text) do
    message = %ReqLLM.Message{
      role: :assistant,
      content: [ReqLLM.Message.ContentPart.text(text)]
    }

    %ReqLLM.Response{
      id: "workspace-persistence-response",
      model: "test:model",
      context: ReqLLM.Context.append(context, message),
      message: message,
      usage: %{input_tokens: 10, output_tokens: 2, total_tokens: 12}
    }
  end

  defp restore_env(key, nil), do: Application.delete_env(:evo_git, key)
  defp restore_env(key, value), do: Application.put_env(:evo_git, key, value)
end
