defmodule EvoGit.Runtime.WorkspaceE2ETest do
  @moduledoc """
  END-TO-END proof of deliverable 11 of the VCT WORKSPACE refactor: "a workspace
  task must be able to run a root agent from dispatch to completion".

  Nothing here is stubbed except the LLM. Every step is the production path:

    * the workspace and its member links live in the APP-GLOBAL `EvoGit.VCT`
      (each member is a LINKED `vct:///projects/<slug>` point, then the workspace
      is created over those points — an unlinked path resolves to `:missing` and
      admission refuses the run);
    * admission is `EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/1` plus
      `build_common_runtime_opts/3`, exactly what the task registry does;
    * the run is `EvoGit.Runtime.Workspace.run/2` — NEVER the
      `:workspace_run_fun` seam, which skips the real machinery;
    * the dispatch is the app-global `EvoGit.AgentScheduler`: a real session, ONE
      real git worktree per member inside that member's OWN repository on ONE
      shared branch, and a REAL worktree of the VCT root repository
      (`<data_dir>/vct`) for the agent itself;
    * the agent's completion goes through `EvoGit.Agent.Completion.Builder`, the
      per-member auto-commit step (`WorkspaceDispatch.commit_pending_members/0`),
      the workspace `CONTEXT.md` commit
      (`WorkspaceDispatch.commit_pending_context/0`) and
      `EvoGit.Runtime.Helpers.workspace_report/4`.

  The LLM is scripted through the `:agent_exchange_llm_call` app-env seam: it
  runs in the SAME exchange worker that carries the workspace process
  dictionary, so it observes the agent's workspace directory (inside its own
  VCT-root worktree) and its member worktrees and writes ONE file into each
  member worktree before answering — which is what makes the per-member commit
  real.

  ## Where the agent works

  A workspace agent's cwd is
  `<vct_root>/.genesis/workers/worker_T<n>_A<m>/workspaces/<slug>` — a directory
  inside a REAL git worktree of the VCT root repository, on the usual
  task-scoped branch `evogit-agent-T<n>-A<m>`. That directory holds ONE
  DIRECTORY SYMLINK per member, named by member `id` and pointing at that
  member's own worktree, plus the workspace's own `CONTEXT.md` COPIED in as a
  REGULAR file (so its commit lands on the agent's VCT branch). There is no
  synthetic, non-git workspace directory anymore.

  The VCT-root worktree is REMOVED when the session ends normally
  (`EvoGit.Agent.Session.terminate/3` → `WorkspaceWorktree.destroy/2`) while its
  branch survives — the branch carries the workspace `CONTEXT.md` commits. The
  report's `vct` entry (`point`, `commit_sha`, `branch_name`) comes from the root
  `%Result{}`'s `workspace_commit`/`workspace_branch`, i.e. no git runs in the
  report step.

  Pinned for BOTH a 1-member and a 2-member workspace:

    1. exactly ONE worktree per member, inside that member's own repository at
       `<member>/.genesis/workers/worker_T<n>_A<m>`;
    2. the SAME branch name in every member repository and one commit per member
       on it;
    3. the members' real working trees are never written (only the framework's
       `.genesis/` appears untracked);
    4. the report's `repos` map has one entry per member `id`
       (`commit_sha`/`branch_name`/`base_sha`), the top-level
       `commit_sha`/`branch_name` mirror the PRIMARY member, and the `vct` entry
       names the workspace point plus the agent's own VCT-root
       `commit_sha`/`branch_name`;
    5. the run answers a normal `{:ok, report}` — never an error;
    6. the agent's cwd was
       `<vct_root>/.genesis/workers/worker_T<n>_A<m>/workspaces/<slug>` inside a
       REAL VCT-root worktree, holding one id-named directory symlink per member
       worktree plus the workspace's own `CONTEXT.md` as a regular file — and
       that worktree was removed when the run ended while its branch survived.

  ## The INTERACTIVE workspace phase

  A third case pins the interactive sibling (`EvoGit.Runtime.WorkspaceSession`)
  end to end, through the task executor's OWN routing: a workspace task whose
  opts carry the STRING `session_mode: "interactive"` starts ONE live session
  instead of a one-shot run. The scripted seam runs in that session's exchange
  worker (same VCT-root worktree, one worktree per member), the session YIELDS and parks
  in `:awaiting_input` (`AgentScheduler.SessionOpts.idle_sessions/0`), and the
  explicit `close_session/1` is what lets the phase's `await_close/2` return and
  finalize into the SAME per-member report. Because the phase forces
  `persistent_state: false`, the run leaves NO durable `agent_state.sqlite` row.

  ## How the member worktrees survive the run

  The workspace root spec has a `nil` `phylo_node` (a workspace owns no single
  repository HEAD), so the create pipeline runs on the MEMBER-scoped spec
  `WorkspaceWorktrees` derives from each member's own HEAD — and the prepare
  step takes that spec EXPLICITLY (`Worktrees.assign_and_prepare_worktree/4`)
  instead of re-reading the workspace root spec from the scheduler row.

  A FINISHED workspace run keeps its member worktrees and the one shared branch
  on them: they ARE the deliverable the report names (`repos` →
  `{commit_sha, branch_name, base_sha}` per member), so `Session.Setup` registers
  them with `keep_on_exit: true` and a NORMAL session exit drops the
  registration without destroying anything. An ABNORMAL exit still salvages and
  reclaims them — which the second case in this file pins directly.

  The agent's OWN worktree of the VCT root repository is NOT part of that
  deliverable: it is registered with a nil branch and removed at the normal
  session end, while the branch it ran on survives in the VCT root.

  ## Why `async: false`

  Named forcing globals: the app-env `:agent_exchange_llm_call` seam (read at
  call time by every exchange worker in the BEAM), the app-global
  `EvoGit.AgentScheduler`'s `model_profiles`/`llm_model` (this module installs a
  resolvable test profile and restores the developer's afterwards), and the
  app-global `EvoGit.VCT` link table plus the `<data_dir>/vct` tree it
  materializes.

  ## Fixtures NEVER inside the checkout

  Every fixture directory is created under `System.tmp_dir!()` with a unique
  name and removed in `on_exit`. A fixture inside the project checkout would let
  any `git` call between members walk UP into the checkout's own repository — the
  exact failure a previous agent hit with a member-less `git add --all`.
  """

  use ExUnit.Case, async: false

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.SessionOpts
  alias EvoGit.AgentScheduler.Store, as: SchedStore
  alias EvoGit.AgentScheduler.WorktreeManager
  alias EvoGit.Runtime.Workspace, as: WorkspaceRuntime
  alias EvoGit.TaskRegistry.RuntimeOpts

  @moduletag timeout: 240_000

  @llm_seam :agent_exchange_llm_call

  # The awaited events are real scheduling/git events; the budget only absorbs
  # host latency under parallel load (see `test/CONTEXT.md` → "Cost Profile").
  @receive_timeout 60_000

  setup do
    scheduler = Process.whereis(EvoGit.AgentScheduler)
    assert is_pid(scheduler)

    original_profiles = GenServer.call(scheduler, {:get_config, :model_profiles})
    original_model = GenServer.call(scheduler, {:get_config, :llm_model})
    original_llm = Application.get_env(:evo_git, @llm_seam)

    # A resolvable model profile: registration resolves a concrete selection
    # before a session can start (the same shape `agent_scheduler_test.exs` and
    # `session_lifecycle_integration_test.exs` use).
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

      # `update_config` rejects a nil llm_model — skip the key when it was nil.
      if original_model != nil do
        GenServer.call(scheduler, {:update_config, [llm_model: original_model]})
      end
    end)

    :ok
  end

  describe "a workspace task runs a root agent from dispatch to completion" do
    test "a ONE-member workspace" do
      assert_workspace_run(1)
    end

    test "a TWO-member workspace" do
      assert_workspace_run(2)
    end
  end

  describe "the interactive workspace phase" do
    test "the session yields, parks in :awaiting_input and closes into the per-member report" do
      %{slug: slug, entry: entry, point: point, member_ids: member_ids, bases: bases} =
        workspace_fixture!("interactive", 2)

      task_id = "ws-session-#{unique()}"
      objective = "improve every member of #{slug} interactively"
      test_pid = self()

      # The SAME seam the one-shot case installs: it runs in the exchange WORKER
      # and writes ONE file into each member worktree, so the yield's per-member
      # auto-commit has real work to commit.
      Application.put_env(:evo_git, @llm_seam, fn context, _tools, _params, agent_id, _retries ->
        observe_and_work!(test_pid, context, agent_id, task_id, entry)
        text = "workspace session done"
        {:implicit_completion, llm_response(context, text), text}
      end)

      # --- admission (the registry's own gate) --------------------------------
      # The same gate as the one-shot run: `persistent_state: true` in, FORCED
      # `false` out, because a workspace session owns one worktree per member and
      # therefore no single restorable run.
      assert {:ok, admitted} = RuntimeOpts.admit_task_path(path: point, persistent_state: true)
      assert admitted[:path] == entry.path
      assert admitted[:vct_point] == point
      assert admitted[:workspace_point] == point
      assert admitted[:persistent_state] == false

      # --- the phase, through the executor's OWN task routing -----------------
      # `session_mode` is a STRING at the data plane and the executor reads the
      # RAW opts, so this routes the workspace task to
      # `EvoGit.Runtime.WorkspaceSession` (NOT the one-shot runtime).
      phase =
        Task.async(fn ->
          EvoGit.TaskRegistry.TaskExecutor.execute_task(
            :evolve,
            admitted ++ [session_mode: "interactive", objective: objective],
            task_id,
            EvoGit.TaskRegistry
          )
        end)

      # The seam ran in the session's exchange worker: the agent's cwd was the
      # `workspaces/<slug>` directory of its own VCT-root worktree and it owned
      # exactly ONE worktree per member — the writable workspace shape, carried
      # across exchanges.
      assert_receive {:seam, seen}, @receive_timeout

      assert seen.workspace_dir ==
               Path.join([seen.vct_worktree, "workspaces", seen.workspace_slug])

      assert seen.workspace_dir_present
      assert map_size(seen.member_worktrees) == length(entry.members)
      assert seen.prompt =~ objective

      for member <- entry.members do
        assert Map.fetch!(seen.member_worktrees, member.id) ==
                 Path.join([member.path, ".genesis", "workers", seen.worker_name])
      end

      # --- the `:awaiting_input` park ----------------------------------------
      # A tool-free reply YIELDS: the session commits the pending member work,
      # parks in `:awaiting_input` and mirrors that fact onto the sched-meta row
      # `idle_sessions/0` reads (a cheap public ETS read — no scheduler call, no
      # fixed sleep).
      idle = await_idle_session!(task_id)
      assert idle.mode == :interactive
      assert is_pid(idle.session_pid)
      assert is_integer(idle.task_number)

      agent_id = idle.agent_id
      assert is_integer(agent_id)
      # The SAME agent the exchange worker ran as: the park is the very session
      # that produced the seam observation, not a re-dispatched replacement.
      assert seen.agent_id == agent_id

      # --- the close ---------------------------------------------------------
      # An idle session ends ONLY by an explicit close (there is no idle TTL):
      # that is what lets the phase's `await_close/2` return. ONE close is enough
      # here: the `:awaiting_input` mirror this test awaited above is published
      # from the session's own post-transition notice, so the machine has already
      # left `:running` and the close is admitted, never `{:bad_state, :running}`.
      assert :ok = EvoGit.AgentScheduler.close_session(agent_id)

      assert {:ok, report} = Task.await(phase, @receive_timeout)

      # The session removed its OWN VCT-root worktree on the normal close, while
      # the branch it ran on survives in the VCT root (it carries the workspace
      # `CONTEXT.md` commits). The destroy may land just after the report, so it
      # is AWAITED (bounded) instead of read bare.
      wait_until(fn -> not File.dir?(seen.vct_worktree) end, @receive_timeout)
      refute File.dir?(seen.vct_worktree)
      assert Git.branch_exists?(seen.vct_root, seen.branch_name)

      # --- the per-member report ---------------------------------------------
      primary_id = primary_member_id(entry)
      assert Map.keys(report.repos) |> Enum.sort() == Enum.sort(member_ids)

      for member <- entry.members do
        member_report = Map.fetch!(report.repos, member.id)
        base = Map.fetch!(bases, member.id)

        assert member_report.base_sha == base
        assert is_binary(member_report.commit_sha)
        refute member_report.commit_sha == base
        assert member_report.branch_name == seen.branch_name

        # The member's commit is reachable in ITS OWN repository, on the ONE
        # branch name every member shares, and it IS the agent's auto-commit.
        assert {:ok, branch_sha} = Git.rev_parse(member.path, seen.branch_name)
        assert branch_sha == member_report.commit_sha
        assert {:ok, subject} = Git.log(member.path, ["-1", "--pretty=%s", seen.branch_name])
        assert subject == "Agent: auto-commit fallback"

        # The member's REAL working tree was never written.
        assert_untouched_member!(member.path, base)
      end

      # The top level mirrors the PRIMARY member.
      assert report.commit_sha == report.repos[primary_id].commit_sha
      assert report.branch_name == seen.branch_name
      assert report.result == "workspace session done"

      # The `vct` entry names the workspace point plus the agent's own VCT-root
      # commit facts, read from the root `%Result{}` (a 12-char short sha when the
      # workspace `CONTEXT.md` committed; nothing else is ever reported).
      assert %{point: ^point, commit_sha: vct_sha, branch_name: vct_branch} = report.vct
      assert vct_sha == nil or (is_binary(vct_sha) and byte_size(vct_sha) == 12)
      assert vct_branch == nil or is_binary(vct_branch)

      assert report.tag == nil

      # --- non-persistence ---------------------------------------------------
      # A workspace session forces `persistent_state: false`, so this run wrote
      # NO durable agent-state row (the honest not-found answer of the store).
      assert EvoGit.AgentState.load(task_id, agent_id) == {:error, :not_found}
    end
  end

  describe "member-worktree teardown" do
    test "the owner's death reclaims EVERY member worktree and its branch" do
      tmp = scratch_dir!("teardown")
      first = init_member!(tmp, "teardown", 1)
      second = init_member!(tmp, "teardown", 2)

      # The branch every member of one workspace run shares.
      branch = "evogit-agent-T1-A#{unique()}"
      first_worktree = add_worktree!(first.path, branch)
      second_worktree = add_worktree!(second.path, branch)

      assert File.dir?(first_worktree)
      assert File.dir?(second_worktree)
      assert Git.branch_exists?(first.path, branch)
      assert Git.branch_exists?(second.path, branch)

      agent_id = 8_825_000 + unique()
      test_pid = self()

      # The OWNER is a throwaway process: the manager monitors it and reclaims
      # every registered worktree when it exits (the session does this with its
      # own pid in production).
      owner =
        spawn(fn ->
          WorktreeManager.register_worktrees(
            agent_id,
            [{first_worktree, first.path, branch}, {second_worktree, second.path, branch}],
            self()
          )

          send(test_pid, {:registered, self()})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:registered, ^owner}, @receive_timeout

      # A NORMAL exit: nothing to salvage, so the reclaim is the plain destroy.
      send(owner, :stop)

      # A destroy is rm_rf → prune → branch delete, so each member's BRANCH
      # removal FOLLOWS its directory removal: they are two independent signals
      # and need ONE wait predicate (never a bare assertion after a dir-only
      # wait — the branch delete is simply not reached yet when the dir appears
      # gone). The budget only absorbs host latency; the reclaimed state is
      # still required, and re-asserted bare below.
      wait_until(
        fn ->
          not File.dir?(first_worktree) and not File.dir?(second_worktree) and
            not Git.branch_exists?(first.path, branch) and
            not Git.branch_exists?(second.path, branch)
        end,
        @receive_timeout
      )

      refute File.dir?(first_worktree)
      refute File.dir?(second_worktree)
      refute Git.branch_exists?(first.path, branch)
      refute Git.branch_exists?(second.path, branch)
    end
  end

  # ---------------------------------------------------------------------------
  # The end-to-end run
  # ---------------------------------------------------------------------------

  defp assert_workspace_run(member_count) do
    %{slug: slug, entry: entry, point: point, member_ids: member_ids, bases: bases} =
      workspace_fixture!("e2e-#{member_count}", member_count)

    task_id = "ws-e2e-#{unique()}"
    objective = "improve every member of #{slug}"
    test_pid = self()

    Application.put_env(:evo_git, @llm_seam, fn context, _tools, _params, agent_id, _retries ->
      observe_and_work!(test_pid, context, agent_id, task_id, entry)
      {:implicit_completion, llm_response(context, "workspace done"), "workspace done"}
    end)

    # --- admission (the registry's own gate) --------------------------------
    assert {:ok, admitted} = RuntimeOpts.admit_task_path(path: point, persistent_state: true)
    assert admitted[:path] == entry.path
    assert admitted[:vct_point] == point
    assert admitted[:workspace_point] == point
    assert admitted[:persistent_state] == false

    assert {nil, runtime_opts} = RuntimeOpts.build_common_runtime_opts(admitted, task_id, :evolve)
    assert runtime_opts[:repo_path] == entry.path
    assert runtime_opts[:task_id] == task_id
    assert %{"point" => ^point} = runtime_opts[:workspace]

    # --- the run ------------------------------------------------------------
    assert {:ok, report} = WorkspaceRuntime.run(objective, runtime_opts)

    # --- (6) the agent's cwd and (1) one worktree per member ----------------
    assert_receive {:seam, seen}, @receive_timeout

    # The agent's cwd was the `workspaces/<slug>` directory of its OWN worktree
    # of the VCT root repository, never a member repository (the BEAM has no
    # per-process OS cwd, so the exchange worker's installed `:repo_path` IS the
    # cwd every tool call and prompt read uses).
    assert seen.workspace_dir == Path.join([seen.vct_worktree, "workspaces", seen.workspace_slug])
    assert is_binary(seen.workspace_slug)
    assert seen.workspace_dir_present

    # That worktree is a REAL worktree of the VCT root, at the task-scoped path
    # the ordinary create pipeline uses (it is destroyed when the run ends, so
    # the live-tree facts come from the seam's own observations above).
    assert seen.vct_worktree ==
             Path.join([seen.vct_root, ".genesis", "workers", seen.worker_name])

    assert File.dir?(seen.vct_root)

    # Exactly ONE worktree per member, at the task-scoped path inside THAT
    # member's own repository — and nothing else under `.genesis/workers/`.
    assert map_size(seen.member_worktrees) == member_count

    for member <- entry.members do
      worktree_path = Map.fetch!(seen.member_worktrees, member.id)
      assert worktree_path == Map.fetch!(seen.expected_worktrees, member.id)

      assert worktree_path ==
               Path.join([member.path, ".genesis", "workers", seen.worker_name])

      assert File.dir?(worktree_path)
      assert File.ls!(Path.join([member.path, ".genesis", "workers"])) == [seen.worker_name]

      # The same branch name in EVERY member repository.
      assert {:ok, branch} = Git.current_branch(worktree_path)
      assert branch == seen.branch_name
      assert {:ok, _base} = Git.rev_parse(worktree_path)
    end

    # During the run the workspace directory held ONE id-named DIRECTORY SYMLINK
    # per member, each pointing at that member's worktree ...
    assert seen.member_links == seen.member_worktrees

    # ... plus the workspace's own `CONTEXT.md` as a REGULAR file (copied, never a
    # symlink, so a later commit lands it on the agent's VCT branch). Its content
    # is byte-identical to what the fixture wrote into the workspace directory.
    assert is_binary(seen.context_md)
    assert seen.context_md == "# #{slug} workspace\n"

    # The session removed its OWN VCT-root worktree once the run ended (the
    # member worktrees and their shared branch are the deliverable and survive
    # it; so does the VCT branch carrying the workspace `CONTEXT.md` commit).
    wait_until(fn -> not File.dir?(seen.vct_worktree) end, @receive_timeout)
    refute File.dir?(seen.vct_worktree)
    assert Git.branch_exists?(seen.vct_root, seen.branch_name)

    # The scripted call saw the REAL assembled objective (the prompt path ran).
    assert seen.prompt =~ objective

    # --- (4) the report ----------------------------------------------------
    primary_id = primary_member_id(entry)
    assert Map.keys(report.repos) |> Enum.sort() == Enum.sort(member_ids)

    for member <- entry.members do
      member_report = Map.fetch!(report.repos, member.id)
      base = Map.fetch!(bases, member.id)

      assert member_report.base_sha == base
      assert is_binary(member_report.commit_sha)
      refute member_report.commit_sha == base
      assert member_report.branch_name == seen.branch_name

      # (2) one commit per changed member, on the shared branch, reachable in
      # THAT member's own repository.
      assert {:ok, branch_sha} = Git.rev_parse(member.path, seen.branch_name)
      assert branch_sha == member_report.commit_sha
      assert {:ok, subject} = Git.log(member.path, ["-1", "--pretty=%s", seen.branch_name])
      assert subject == "Agent: auto-commit fallback"
      assert {:ok, "2"} = Git.run(["rev-list", "--count", seen.branch_name], member.path)

      # (3) the member's REAL working tree was never written.
      assert_untouched_member!(member.path, base)
    end

    # The top level mirrors the PRIMARY member.
    assert report.commit_sha == report.repos[primary_id].commit_sha
    assert report.branch_name == seen.branch_name
    assert report.result == "workspace done"

    # The `vct` entry names the workspace point plus the agent's own VCT-root
    # commit facts, read from the root `%Result{}` (a 12-char short sha when the
    # workspace `CONTEXT.md` committed; nothing else is ever reported).
    assert %{point: ^point, commit_sha: vct_sha, branch_name: vct_branch} = report.vct
    assert vct_sha == nil or (is_binary(vct_sha) and byte_size(vct_sha) == 12)
    assert vct_branch == nil or is_binary(vct_branch)

    # (5) a normal report, not an error.
    assert is_map(report)
    assert report.tag == nil
  end

  # The fixture both workspace phases share: a real workspace point with
  # `member_count` REAL member repositories, EVERY member linked as a project
  # point (an unlinked member resolves to `:missing` and admission refuses the
  # run), the workspace's own committable `CONTEXT.md`, and the per-member BASE
  # map captured BEFORE any agent runs.
  defp workspace_fixture!(label, member_count) do
    tmp = scratch_dir!(label)
    slug = "#{label}-#{unique()}"

    members =
      for index <- 1..member_count do
        member = init_member!(tmp, slug, index)
        # EVERY member must be a LINKED project point before the workspace is
        # created: an unlinked member resolves to `:missing` and admission
        # refuses the run.
        Map.put(member, :link, project_link!(slug, index, member.path))
      end

    assert {:ok, workspace_link} =
             EvoGit.VCT.create_workspace(
               "E2E #{slug} workspace",
               Enum.map(members, fn member -> %{point: member.link} end)
             )

    on_exit(fn -> EvoGit.VCT.forget(workspace_link.point) end)

    point = workspace_link.point
    # The canonical workspace point admission accepts (its slug derives from the
    # workspace NAME).
    assert EvoGit.Core.Workspace.point?(point)

    # The RESOLVED workspace entry is what admission and the runtime see.
    assert {:ok, entry} = EvoGit.VCT.workspace_entries(point, [])
    assert length(entry.members) == member_count

    member_ids = Enum.map(entry.members, & &1.id)
    assert Enum.uniq(member_ids) == member_ids
    assert entry.path
    assert File.dir?(entry.path)

    # The ONE auditable artifact a workspace run commits in the VCT root.
    File.write!(Path.join(entry.path, "CONTEXT.md"), "# #{slug} workspace\n")

    bases =
      Map.new(entry.members, fn member ->
        {member.id, rev_parse!(member.path)}
      end)

    %{
      slug: slug,
      entry: entry,
      point: point,
      member_ids: member_ids,
      bases: bases
    }
  end

  # ---------------------------------------------------------------------------
  # The scripted LLM seam (runs in the exchange worker)
  # ---------------------------------------------------------------------------

  # Observes the agent's workspace process context and writes ONE file into each
  # member worktree, so the completion's per-member auto-commit has real work to
  # commit.
  defp observe_and_work!(test_pid, context, agent_id, task_id, entry) do
    workspace_dir = Process.get(:repo_path)
    vct_worktree = Process.get(:vct_worktree)
    vct_root = Process.get(:vct_root)
    # Read defensively: the workspace facts are a STRING-keyed map, and a missing
    # slug is REPORTED to the test rather than raised inside the seam.
    slug = Map.get(Process.get(:workspace) || %{}, "slug")
    member_worktrees = Process.get(:member_worktrees) || %{}

    {:ok, agent_state} = SchedStore.get_agent_state(agent_id)
    {:ok, meta} = SchedStore.get_sched_meta(agent_id)

    worker_name = "worker_T#{meta.task_number}_A#{agent_state.task_local_id}"

    expected_worktrees =
      Map.new(entry.members, fn member ->
        {member.id, Path.join([member.path, ".genesis", "workers", worker_name])}
      end)

    for {member_id, worktree_path} <- member_worktrees do
      File.write!(Path.join(worktree_path, "work-#{member_id}.txt"), "work by #{member_id}\n")
    end

    # What the workspace directory looks like DURING the run (the worktree is
    # removed when the run ends, so this observation is the only chance to see
    # it): ONE id-named directory symlink per member worktree plus the
    # workspace's own `CONTEXT.md` as a regular file.
    member_links =
      Map.new(member_worktrees, fn {member_id, _worktree_path} ->
        {member_id, File.read_link!(Path.join(workspace_dir, member_id))}
      end)

    send(test_pid, {
      :seam,
      %{
        agent_id: agent_id,
        workspace_dir: workspace_dir,
        workspace_dir_present: File.dir?(workspace_dir),
        workspace_slug: slug,
        vct_worktree: vct_worktree,
        vct_root: vct_root,
        member_links: member_links,
        context_md: read_context_md(workspace_dir),
        member_worktrees: member_worktrees,
        expected_worktrees: expected_worktrees,
        worker_name: worker_name,
        local_id: agent_state.task_local_id,
        branch_name: "evogit-agent-T#{meta.task_number}-A#{agent_state.task_local_id}",
        prompt: context_text(context),
        task_id: task_id
      }
    })

    :ok
  end

  # The worktree's copied workspace `CONTEXT.md`, or `nil` when it is missing —
  # a missing file is REPORTED to the test instead of raising inside the seam.
  defp read_context_md(workspace_dir) do
    case File.read(Path.join(workspace_dir, "CONTEXT.md")) do
      {:ok, content} -> content
      {:error, _reason} -> nil
    end
  end

  # A plain-text completion response (the shape ReqLLM produces: the assistant
  # message is already appended to the response's own context).
  defp llm_response(context, text) do
    message = %ReqLLM.Message{
      role: :assistant,
      content: [ReqLLM.Message.ContentPart.text(text)]
    }

    %ReqLLM.Response{
      id: "workspace-e2e-response",
      model: "test:model",
      context: ReqLLM.Context.append(context, message),
      message: message,
      usage: %{input_tokens: 10, output_tokens: 2, total_tokens: 12}
    }
  end

  # Every text content part of every message, joined — enough to observe the
  # objective the scripted call was handed.
  defp context_text(%ReqLLM.Context{messages: messages}) when is_list(messages) do
    messages
    |> Enum.map(&message_text/1)
    |> Enum.join("\n")
  end

  defp context_text(_context), do: ""

  defp message_text(%ReqLLM.Message{content: content}) when is_list(content) do
    content
    |> Enum.filter(&(&1.type == :text))
    |> Enum.map_join("", & &1.text)
  end

  defp message_text(%ReqLLM.Message{content: content}) when is_binary(content), do: content
  defp message_text(_message), do: ""

  # ---------------------------------------------------------------------------
  # Fixtures (ALWAYS under `System.tmp_dir!()`, never inside the checkout)
  # ---------------------------------------------------------------------------

  defp unique, do: System.unique_integer([:positive])

  defp scratch_dir!(label) do
    dir = Path.join(System.tmp_dir!(), "evogit_ws_e2e_#{label}_#{unique()}")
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
    point = "vct:///projects/ws-e2e-#{slug}-#{index}"
    assert {:ok, link} = EvoGit.VCT.ensure_link(point, path)
    on_exit(fn -> EvoGit.VCT.forget(link.point) end)
    link.point
  end

  # A real worktree of `repo`, checked out on `branch` at its HEAD — the shape
  # the workspace dispatch produces, without the dispatch.
  defp add_worktree!(repo, branch) do
    path = Path.join([repo, ".genesis", "workers", "worker_T1_A#{unique()}"])
    assert {:ok, _} = Git.create_branch(repo, branch, rev_parse!(repo))
    assert {:ok, _} = Git.run(["worktree", "add", path, branch], repo)
    path
  end

  defp primary_member_id(entry) do
    case Enum.find(entry.members, &(&1.role == "primary")) do
      %{id: id} -> id
      nil -> entry.members |> List.first() |> Map.fetch!(:id)
    end
  end

  # A member repository's REAL working tree: still at its own HEAD, and nothing
  # untracked except the framework's `.genesis/` directory.
  defp assert_untouched_member!(repo, sha) do
    assert {:ok, ^sha} = Git.rev_parse(repo)
    assert {:ok, status} = Git.status(repo)

    assert Enum.all?(String.split(status, "\n", trim: true), fn line ->
             String.starts_with?(line, "?? .genesis/")
           end)
  end

  defp rev_parse!(path) do
    assert {:ok, sha} = Git.rev_parse(path)
    sha
  end

  # ---------------------------------------------------------------------------
  # Bounded waits / app env
  # ---------------------------------------------------------------------------

  defp wait_until(fun, timeout) do
    do_wait_until(fun, System.monotonic_time(:millisecond) + timeout, timeout, 1)
  end

  # The `:awaiting_input` mirror entry of THIS task's interactive session. The
  # park happens only after the exchange committed its member work, so it is
  # AWAITED (bounded) instead of slept on.
  defp await_idle_session!(task_id) do
    wait_until(fn -> idle_session(task_id) != nil end, @receive_timeout)
    idle_session(task_id)
  end

  defp idle_session(task_id) do
    Enum.find(SessionOpts.idle_sessions(), &(&1.task_id == task_id))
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

  # Restore a seam nil-aware: delete the key when it was originally unset, so the
  # production (default-inert) path is left byte-identical.
  defp restore_env(key, nil), do: Application.delete_env(:evo_git, key)
  defp restore_env(key, value), do: Application.put_env(:evo_git, key, value)
end
