defmodule EvoGit.AgentScheduler.WorktreeFrameworkGuardTest do
  @moduledoc """
  Pins the restart-teardown guard that keeps worktree cleanup away from the VCT
  FRAMEWORK repository (`EvoGit.VCT.root_dir/0`, `<data_dir>/vct`).

  A workspace run's agents own REAL git worktrees of the VCT root at
  `<vct_root>/.genesis/workers/worker_T<n>_A<m>`, and a crash-restart rebuild
  pairs the FIRST tracked worktree with the durable `agent_state.repo_root` —
  which for a workspace agent is a path inside `<data_dir>/vct`. A naive
  teardown could therefore `rm -rf`/prune inside the framework repository.
  Removing the agent's OWN worktree stays allowed; destroying the repository
  does not.

  The guard itself is
  `EvoGit.AgentScheduler.WorkspaceWorktree.framework_root?/1,2` (TOTAL, true for
  the VCT root, `<vct_root>/.genesis`, an ANCESTOR of the VCT root, and anything
  under `<vct_root>/.genesis` outside the workers directory). These tests prove
  each teardown surface CONSULTS it:

    1. `Worktrees.destroy/3` (the last line of defence);
    2. the create-path leftover removal (`Worktrees.prepare_new_worktree/5`);
    3. `WorktreeManager.destroy_worktree/3` (the manager's per-agent teardown);
    4. `WorktreeRegistry.put/2` (a framework element is never even tracked).

  Fixtures are REAL git repositories under `EvoGit.VCT.root_dir/0` — in the test
  VM that is this run's UNIQUE temp data dir (`config/test.exs` points
  `:evo_git, :data_dir` at a per-run temp tree), never the developer's real one.
  `async: false`: the WorktreeManager is a named GenServer and the VCT root is
  the app-global one.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.WorktreeManager
  alias EvoGit.AgentScheduler.WorktreeRegistry
  alias EvoGit.AgentScheduler.WorkspaceWorktree
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode

  defmodule DummyAgent do
    @moduledoc false
  end

  @probe_name "framework_guard_probe.txt"
  @probe_content "the VCT framework repository must survive every teardown\n"

  setup_all do
    EvoGit.Adapters.CowWorktree.disable()
    on_exit(fn -> :persistent_term.erase(:evogit_cow_worktree_enabled) end)
    :ok
  end

  setup do
    # This run's UNIQUE temp data dir's VCT root — never the real data dir.
    vct_root = EvoGit.VCT.root_dir()
    File.mkdir_p!(vct_root)

    # At least one commit, so a real linked worktree can be created from it.
    # The probe file is TRACKED, so its survival also proves the working tree
    # was not wiped.
    probe = Path.join(vct_root, @probe_name)
    File.write!(probe, @probe_content)

    case Git.rev_parse(vct_root) do
      {:ok, _sha} ->
        :ok

      {:error, _unborn} ->
        {:ok, _} = Git.add(vct_root, @probe_name)
        {:ok, _} = Git.commit(vct_root, "framework guard probe")
    end

    {:ok, base_sha} = Git.rev_parse(vct_root)

    ensure_ets_table(:evogit_agent_summary)
    ensure_ets_table(:evogit_sched_meta)

    on_exit(fn -> cleanup_worker_dir(vct_root) end)

    {:ok, vct_root: vct_root, probe: probe, base_sha: base_sha}
  end

  describe "the guard predicate" do
    test "names the framework repository and NOT an agent worktree", %{vct_root: vct_root} do
      assert WorkspaceWorktree.framework_root?(vct_root)
      assert WorkspaceWorktree.framework_root?(Path.join(vct_root, ".genesis"))
      assert WorkspaceWorktree.framework_root?(Path.dirname(vct_root))

      refute WorkspaceWorktree.framework_root?(
               Path.join([vct_root, ".genesis/workers", "worker_T1_A1"])
             )

      refute WorkspaceWorktree.framework_root?(Path.join(System.tmp_dir!(), "some-other-repo"))
    end
  end

  describe "Worktrees.destroy/3 (last line of defence)" do
    test "refuses the VCT root itself and leaves the repository intact", %{
      vct_root: vct_root,
      probe: probe
    } do
      log =
        capture_log(fn ->
          assert :ok = Worktrees.destroy(vct_root, vct_root, "evogit-agent-T9-A1")
        end)

      assert log =~ "Refusing to destroy framework repository path #{vct_root}"
      assert File.dir?(Path.join(vct_root, ".git"))
      assert File.read!(probe) == @probe_content
    end

    test "refuses <vct_root>/.genesis and does not touch it", %{
      vct_root: vct_root,
      base_sha: base_sha
    } do
      genesis_dir = Path.join(vct_root, ".genesis")
      worker_dir = Path.join(genesis_dir, "workers/worker_T9_A1")
      File.mkdir_p!(worker_dir)
      # A base commit must never be deleted by a "branch delete" rooted here.
      assert {:ok, ^base_sha} = Git.rev_parse(vct_root)

      log =
        capture_log(fn ->
          assert :ok = Worktrees.destroy(vct_root, genesis_dir, "evogit-agent-T9-A1")
        end)

      assert log =~ "Refusing to destroy framework repository path #{genesis_dir}"
      assert File.dir?(worker_dir)
      assert {:ok, ^base_sha} = Git.rev_parse(vct_root)
    end

    test "refuses an ANCESTOR of the VCT root", %{vct_root: vct_root, probe: probe} do
      ancestor = Path.dirname(vct_root)

      log =
        capture_log(fn ->
          assert :ok = Worktrees.destroy(ancestor, ancestor, "evogit-agent-T9-A1")
        end)

      assert log =~ "Refusing to destroy framework repository path #{ancestor}"
      assert File.dir?(Path.join(vct_root, ".git"))
      assert File.read!(probe) == @probe_content
    end

    test "STILL destroys the agent's OWN worktree under .genesis/workers", %{
      vct_root: vct_root,
      probe: probe,
      base_sha: base_sha
    } do
      worktree = Path.join([vct_root, ".genesis/workers", "worker_T9_A1"])
      File.mkdir_p!(Path.dirname(worktree))

      assert {:ok, _} = Git.add_worktree(vct_root, worktree, base_sha, "evogit-agent-T9-A1")
      assert File.dir?(worktree)

      # The guard does NOT fire for the agent's own worktree.
      refute WorkspaceWorktree.framework_root?(worktree)

      assert :ok = Worktrees.destroy(vct_root, worktree, "evogit-agent-T9-A1")

      refute File.exists?(worktree)
      # The framework repository itself survives ...
      assert File.dir?(Path.join(vct_root, ".git"))
      assert File.read!(probe) == @probe_content
      # ... and no longer lists the removed worktree.
      assert {:ok, listing} = Git.run(["worktree", "list", "--porcelain"], vct_root)
      refute listing =~ worktree
      # The agent branch is gone too (a plain branch delete inside the repo).
      assert {:error, _} = Git.rev_parse(vct_root, "evogit-agent-T9-A1")
    end
  end

  describe "WorktreeRegistry (a framework element is never tracked)" do
    test "put/2 drops a framework-root element and keeps a normal worker worktree", %{
      vct_root: vct_root
    } do
      agent_info = %{status: :live, monitor_ref: nil}

      dropped =
        WorktreeRegistry.put(agent_info, [
          WorktreeRegistry.worktree(vct_root, vct_root, "evogit-agent-T9-A1", nil)
        ])

      assert WorktreeRegistry.all(dropped) == []
      assert dropped == agent_info

      # A mixed list keeps ONLY the ordinary worker worktree.
      normal = Path.join([vct_root, ".genesis/workers", "worker_T9_A2"])

      mixed =
        WorktreeRegistry.put(agent_info, [
          WorktreeRegistry.worktree(vct_root, vct_root, "evogit-agent-T9-A1", nil),
          WorktreeRegistry.worktree(normal, vct_root, "evogit-agent-T9-A2", nil)
        ])

      assert [%{worktree_path: ^normal}] = WorktreeRegistry.all(mixed)
    end

    test "register/3 refuses a framework-only registration entirely", %{vct_root: vct_root} do
      agent_id = unique_agent_id()

      assert :ok =
               WorktreeManager.register_worktrees(
                 agent_id,
                 [{vct_root, vct_root, "evogit-agent-T9-A1"}],
                 nil
               )

      info = manager_agent_info(agent_id)
      assert info == nil or WorktreeRegistry.all(info) == []

      drop_registration(agent_id)
    end
  end

  describe "WorktreeManager end-to-end teardown" do
    test "a framework-root registration is dropped, so owner exit destroys nothing", %{
      vct_root: vct_root,
      probe: probe
    } do
      agent_id = unique_agent_id()
      owner = spawn(fn -> Process.sleep(:infinity) end)

      assert :ok =
               WorktreeManager.register_worktrees(
                 agent_id,
                 [{vct_root, vct_root, "evogit-agent-T9-A1"}],
                 owner
               )

      # Registration REFUSES the element (item 4 above): nothing is tracked
      # (and, because every element was dropped, no worktree-less entry is even
      # created), so no teardown can start on the framework path.
      info = manager_agent_info(agent_id)
      assert info == nil or WorktreeRegistry.all(info) == []

      ref = Process.monitor(owner)
      # `:shutdown` is a clean exit reason (no salvage) — the DOWN teardown
      # runs exactly like a completed agent's.
      Process.exit(owner, :shutdown)
      assert_receive {:DOWN, ^ref, :process, ^owner, :shutdown}

      # Synchronous barrier behind the manager's DOWN handling, then assert the
      # framework repository is untouched.
      assert {:ok, _} = WorktreeManager.kept_registration_owner(vct_root)

      assert File.dir?(Path.join(vct_root, ".git"))
      assert File.read!(probe) == @probe_content

      drop_registration(agent_id)
    end
  end

  describe "create-path leftover removal" do
    test "prepare_new_worktree/5 refuses a framework path as a leftover", %{vct_root: vct_root} do
      agent_id = unique_agent_id()
      spec = AgentSpec.new(%ContextNode{path: "./", repo: vct_root}, nil, DummyAgent, "objective")
      meta = put_agent_rows!(agent_id, spec, vct_root)

      log =
        capture_log(fn ->
          assert {:error, {:worktree_create_failed, message}} =
                   Worktrees.prepare_new_worktree(agent_id, vct_root, vct_root, spec, meta)

          assert message == "refusing to remove framework repository path #{vct_root}"
        end)

      assert log =~ "Refusing to remove framework repository path #{vct_root}"
      assert File.dir?(Path.join(vct_root, ".git"))

      delete_agent_rows(agent_id)
    end
  end

  describe "ordinary worktrees (regression)" do
    test "a plain repository's agent worktree outside the VCT tree is STILL destroyed" do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "evogit_framework_guard_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      {:ok, _} = Git.init(tmp)
      File.write!(Path.join(tmp, "README.md"), "# plain repo\n")
      {:ok, _} = Git.add(tmp, "README.md")
      {:ok, _} = Git.commit(tmp, "initial commit")
      {:ok, base_sha} = Git.rev_parse(tmp)

      worktree = Path.join([tmp, ".genesis/workers", "worker_T1_A1"])
      File.mkdir_p!(Path.dirname(worktree))

      assert {:ok, _} = Git.add_worktree(tmp, worktree, base_sha, "evogit-agent-T1-A1")
      assert File.dir?(worktree)
      refute WorkspaceWorktree.framework_root?(worktree)

      assert :ok = Worktrees.destroy(tmp, worktree, "evogit-agent-T1-A1")

      refute File.exists?(worktree)
      assert File.dir?(Path.join(tmp, ".git"))
      assert File.read!(Path.join(tmp, "README.md")) == "# plain repo\n"
    end
  end

  # --- Helpers ---

  defp cleanup_worker_dir(vct_root) do
    workers = Path.join(vct_root, ".genesis/workers")

    if File.dir?(workers) do
      File.rm_rf!(workers)
    end

    Git.run(["worktree", "prune"], vct_root)
    :ok
  end

  defp manager_agent_info(agent_id) do
    case Process.whereis(WorktreeManager) do
      pid when is_pid(pid) -> Map.get(:sys.get_state(pid).agents, agent_id)
      nil -> nil
    end
  end

  defp drop_registration(agent_id) do
    pid = Process.whereis(WorktreeManager)

    if is_pid(pid) do
      :sys.replace_state(pid, fn state ->
        %{state | agents: Map.delete(state.agents, agent_id)}
      end)
    end

    delete_agent_rows(agent_id)
  end

  defp put_agent_rows!(agent_id, spec, repo_root) do
    meta = %SchedMeta{
      id: agent_id,
      depth: 0,
      spec: spec,
      retries: 0,
      task_number: 9,
      task_id: "framework-guard-#{unique_agent_id()}"
    }

    Store.put_agent_state(agent_id, %AgentState{
      context_node: %ContextNode{path: "./", repo: repo_root},
      llm_model: "test:model",
      max_retries: 3,
      max_depth: 8,
      repo_root: repo_root,
      task_local_id: 1
    })

    Store.put_sched_meta(agent_id, meta)
    meta
  end

  defp delete_agent_rows(agent_id) do
    if :ets.whereis(:evogit_agent_summary) != :undefined,
      do: :ets.delete(:evogit_agent_summary, agent_id)

    if :ets.whereis(:evogit_sched_meta) != :undefined,
      do: :ets.delete(:evogit_sched_meta, agent_id)
  end

  defp ensure_ets_table(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [:set, :named_table, :public])
    end
  end

  defp unique_agent_id, do: :erlang.unique_integer([:positive])
end
