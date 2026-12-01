defmodule EvoGit.AgentScheduler.WorkspaceTaskNumberTest do
  @moduledoc """
  Pins the TWO halves of the workspace task-number fix
  (`docs/workspace-model.md` §3):

    * **Numbering** — a WORKSPACE run's task number is derived from its PRIMARY
      MEMBER repository, so two consecutive workspace tasks on the same member
      repos use `worker_T1_A<m>` / `evogit-agent-T1-A<m>` then
      `worker_T2_A<m>` / `evogit-agent-T2-A<m>` instead of colliding on `T1`;
    * **Retention** — the FIRST task's member worktrees AND their shared branch
      still exist after the second task starts, after the first task's normal
      keep-on-exit completion, and after the second task's own cleanup runs;
    * **Refusal** — a leftover that provably belongs to ANOTHER task (its worker
      directory, its branch name, its checked-out branch, or a live
      `keep_on_exit` registration) is REFUSED with
      `{:error, {:worktree_create_failed, msg}}`, never destroyed.

  Real temp git repositories, the REAL create pipeline
  (`WorkspaceWorktrees.ensure_all/5` → `Worktrees.prepare_new_worktree/5`) and
  the app-global `EvoGit.AgentScheduler.WorktreeManager` are used; only the LLM
  and the scheduler session are absent, because no agent runs here.

  `async: false`: the WorktreeManager is a named GenServer with shared state and
  the CoW flag is a global persistent term (disabled so every create takes the
  plain `git worktree add` path, like `worktrees_test.exs`).
  """

  use ExUnit.Case, async: false

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.WorktreeManager
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.AgentScheduler.WorkspaceLifecycle
  alias EvoGit.AgentScheduler.WorkspaceWorktrees
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.Workspace

  defmodule DummyAgent do
    @moduledoc false
  end

  setup_all do
    EvoGit.Adapters.CowWorktree.disable()
    on_exit(fn -> :persistent_term.erase(:evogit_cow_worktree_enabled) end)
    :ok
  end

  setup do
    ensure_ets_table(:evogit_agent_summary)
    ensure_ets_table(:evogit_sched_meta)

    tmp = Path.join(System.tmp_dir!(), "evogit_ws_task_number_#{unique()}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, tmp: tmp}
  end

  describe "workspace task numbering" do
    test "derives the number from the PRIMARY member repository, not the workspace dir", %{
      tmp: tmp
    } do
      alpha = init_member!(tmp, "alpha")
      beta = init_member!(tmp, "beta")
      # A leftover run in the PRIMARY member: the next number is 5.
      File.mkdir_p!(Path.join(Worktrees.workers_dir(beta.path), "worker_T4_A1"))

      # The primary member is NOT the first entry: the ROLE decides.
      workspace =
        workspace_of([
          member("alpha", "member", alpha.path),
          member("beta", "primary", beta.path)
        ])

      spec = workspace_spec(workspace)

      # The workspace's PHYSICAL directory (the ordinary repo-root answer) has
      # no `.genesis/workers`, so the old rule would always answer 1.
      refute File.dir?(Worktrees.workers_dir(workspace.path))

      assert WorkspaceLifecycle.next_task_number(spec, workspace.path) == 5
    end

    test "an ordinary spec keeps the pre-existing repo-root scan byte-identically", %{tmp: tmp} do
      repo = init_member!(tmp, "ordinary")
      File.mkdir_p!(Path.join(Worktrees.workers_dir(repo.path), "worker_T7_A2"))

      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: repo.path},
          nil,
          DummyAgent,
          "ordinary objective",
          []
        )

      assert WorkspaceLifecycle.next_task_number(spec, repo.path) == 8
    end

    test "two consecutive workspace runs use T1 then T2 and the first deliverable survives", %{
      tmp: tmp
    } do
      alpha = init_member!(tmp, "alpha")
      beta = init_member!(tmp, "beta")
      workspace = workspace_fixture([alpha, beta])
      spec = workspace_spec(workspace)

      # --- run 1 -------------------------------------------------------------
      assert WorkspaceLifecycle.next_task_number(spec, workspace.path) == 1
      agent1 = unique_agent_id()
      meta1 = put_agent_rows!(agent1, spec, workspace.path, task_number: 1, task_local_id: 1)
      paths1 = WorkspaceWorktrees.paths(workspace, meta1, 1)

      assert Enum.all?(Map.values(paths1), &String.ends_with?(&1, "worker_T1_A1"))

      assert {:ok, created1} =
               WorkspaceWorktrees.ensure_all(workspace, paths1, spec, meta1, agent1)

      assert created1 == paths1

      branch1 = "evogit-agent-T1-A1"

      for member <- [alpha, beta] do
        assert File.dir?(Map.fetch!(paths1, member.id))
        assert Git.branch_exists?(member.path, branch1)
      end

      # A NORMAL exit of a workspace session DROPS the keep_on_exit registration
      # and leaves every member worktree + the shared branch standing.
      release_kept_registration!(agent1, paths1, [alpha, beta], branch1)

      assert kept_owner(Map.fetch!(paths1, alpha.id)) == {:ok, nil}

      for member <- [alpha, beta] do
        assert File.dir?(Map.fetch!(paths1, member.id))
        assert Git.branch_exists?(member.path, branch1)
      end

      # --- run 2 -------------------------------------------------------------
      assert WorkspaceLifecycle.next_task_number(spec, workspace.path) == 2
      agent2 = unique_agent_id()
      meta2 = put_agent_rows!(agent2, spec, workspace.path, task_number: 2, task_local_id: 1)
      paths2 = WorkspaceWorktrees.paths(workspace, meta2, 1)

      assert Enum.all?(Map.values(paths2), &String.ends_with?(&1, "worker_T2_A1"))
      refute paths2 == paths1

      assert {:ok, created2} =
               WorkspaceWorktrees.ensure_all(workspace, paths2, spec, meta2, agent2)

      assert created2 == paths2

      branch2 = "evogit-agent-T2-A1"

      for member <- [alpha, beta] do
        assert File.dir?(Map.fetch!(paths2, member.id))
        assert Git.branch_exists?(member.path, branch2)
        # The FIRST task's deliverable is intact: its worktree and its branch.
        assert File.dir?(Map.fetch!(paths1, member.id))
        assert Git.branch_exists?(member.path, branch1)
        refute branch1 == branch2
      end

      # --- run 2's own cleanup never touches run 1 --------------------------
      assert :ok = WorkspaceWorktrees.cleanup(created2, workspace)

      for member <- [alpha, beta] do
        refute File.dir?(Map.fetch!(paths2, member.id))
        refute Git.branch_exists?(member.path, branch2)
        assert File.dir?(Map.fetch!(paths1, member.id))
        assert Git.branch_exists?(member.path, branch1)
      end
    end
  end

  describe "leftover owned by another task" do
    test "is refused (never destroyed) when the worker DIRECTORY names another task", %{tmp: tmp} do
      repo = init_member!(tmp, "alpha")
      leftover = Path.join(Worktrees.workers_dir(repo.path), "worker_T9_A1")
      File.mkdir_p!(Path.dirname(leftover))
      assert {:ok, _} = Git.add_worktree(repo.path, leftover, repo.sha, "evogit-agent-T9-A1")

      agent_id = unique_agent_id()
      spec = plain_spec(repo.path)

      # THIS agent is task 1 — the leftover names task 9.
      meta = put_agent_rows!(agent_id, spec, repo.path, task_number: 1, task_local_id: 1)

      assert {:error, {:worktree_create_failed, msg}} =
               Worktrees.prepare_new_worktree(agent_id, repo.path, leftover, spec, meta)

      assert msg =~ "reserved by another task"
      # Nothing was removed: the deliverable is still on disk.
      assert File.dir?(leftover)
      assert Git.branch_exists?(repo.path, "evogit-agent-T9-A1")
    end

    test "is refused when the leftover's CHECKED-OUT BRANCH names another task", %{tmp: tmp} do
      repo = init_member!(tmp, "alpha")
      # The path itself carries NO task number, so only the branch checked out
      # INSIDE the leftover proves the foreign ownership.
      leftover = Path.join(Worktrees.workers_dir(repo.path), "retry-slot")
      File.mkdir_p!(Path.dirname(leftover))
      assert {:ok, _} = Git.add_worktree(repo.path, leftover, repo.sha, "evogit-agent-T9-A1")

      agent_id = unique_agent_id()
      spec = plain_spec(repo.path)
      meta = put_agent_rows!(agent_id, spec, repo.path, task_number: 1, task_local_id: 1)

      assert {:error, {:worktree_create_failed, msg}} =
               Worktrees.prepare_new_worktree(agent_id, repo.path, leftover, spec, meta)

      assert msg =~ "checked-out branch"
      assert File.dir?(leftover)
      assert Git.branch_exists?(repo.path, "evogit-agent-T9-A1")
    end

    test "is refused when a LIVE keep_on_exit registration still owns the path", %{tmp: tmp} do
      repo = init_member!(tmp, "alpha")
      leftover = Path.join(Worktrees.workers_dir(repo.path), "worker_T1_A1")

      # A retained deliverable of another (still registered) workspace run.
      keeper_id = unique_agent_id()

      keeper =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert :ok =
               WorktreeManager.register_worktrees(
                 keeper_id,
                 [{leftover, repo.path, "evogit-agent-T1-A1"}],
                 keeper,
                 keep_on_exit: true
               )

      assert kept_owner(leftover) == {:ok, keeper_id}

      agent_id = unique_agent_id()
      spec = plain_spec(repo.path)
      # The SAME task number as the path/branch: only the registry can tell.
      meta = put_agent_rows!(agent_id, spec, repo.path, task_number: 1, task_local_id: 1)

      assert {:error, {:worktree_create_failed, msg}} =
               Worktrees.prepare_new_worktree(agent_id, repo.path, leftover, spec, meta)

      assert msg =~ "reserved"
      refute File.dir?(leftover)

      # A NORMAL exit drops the kept registration without destroying anything.
      send(keeper, :stop)
      assert wait_until(fn -> kept_owner(leftover) == {:ok, nil} end)
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp init_member!(tmp, name) do
    path = Path.join(tmp, "member-#{name}")
    File.mkdir_p!(path)
    assert {:ok, _} = Git.init(path)
    File.write!(Path.join(path, "README.md"), "# member #{name}\n")
    assert {:ok, _} = Git.add(path, "README.md")
    assert {:ok, _} = Git.commit(path, "initial")
    assert {:ok, sha} = Git.rev_parse(path)
    %{id: name, path: path, sha: sha}
  end

  defp member(id, role, path) do
    %Workspace.Member{
      id: id,
      role: role,
      name: id,
      path: path,
      point: "vct:///projects/#{id}"
    }
  end

  # One workspace over explicit member structs.
  defp workspace_of(members) do
    slug = "task-number-#{unique()}"

    %Workspace{
      point: "vct:///workspaces/#{slug}",
      slug: slug,
      name: "Task Number Workspace",
      description: nil,
      path: Path.join(System.tmp_dir!(), "evogit_ws_physical_#{unique()}"),
      members: members
    }
  end

  # The default fixture: the first member is primary (`init_member!` maps).
  defp workspace_fixture([first | rest]) do
    workspace_of([
      member(first.id, "primary", first.path)
      | Enum.map(rest, &member(&1.id, "member", &1.path))
    ])
  end

  defp workspace_spec(workspace) do
    AgentSpec.new(
      %ContextNode{path: "./", repo: workspace.path},
      nil,
      DummyAgent,
      "workspace objective",
      workspace: Workspace.to_map(workspace)
    )
  end

  defp plain_spec(repo_root) do
    AgentSpec.new(
      %ContextNode{path: "./", repo: repo_root},
      nil,
      DummyAgent,
      "ordinary objective",
      []
    )
  end

  # Writes the two ETS rows the create pipeline reads and answers the meta it
  # stored (with the requested task number).
  defp put_agent_rows!(agent_id, spec, repo_root, opts) do
    task_local_id = Keyword.fetch!(opts, :task_local_id)
    task_number = Keyword.fetch!(opts, :task_number)

    meta = %SchedMeta{
      id: agent_id,
      depth: 0,
      spec: spec,
      retries: 0,
      task_number: task_number,
      task_id: "workspace-task-#{unique()}"
    }

    Store.put_agent_state(agent_id, %AgentState{
      context_node: %ContextNode{path: "./", repo: repo_root},
      llm_model: "test:model",
      max_retries: 3,
      max_depth: 8,
      repo_root: repo_root,
      task_local_id: task_local_id
    })

    Store.put_sched_meta(agent_id, meta)
    on_exit(fn -> delete_agent_rows(agent_id) end)
    meta
  end

  defp delete_agent_rows(agent_id) do
    if :ets.whereis(:evogit_agent_summary) != :undefined,
      do: :ets.delete(:evogit_agent_summary, agent_id)

    if :ets.whereis(:evogit_sched_meta) != :undefined,
      do: :ets.delete(:evogit_sched_meta, agent_id)
  end

  # Registers a workspace run's member worktrees with `keep_on_exit: true`
  # under a throwaway owner and lets that owner exit NORMALLY — the production
  # completion path, which drops the registration and keeps the worktrees.
  defp release_kept_registration!(agent_id, paths, members, branch) do
    test_pid = self()

    owner =
      spawn(fn ->
        result =
          WorktreeManager.register_worktrees(
            agent_id,
            Enum.map(members, &{Map.fetch!(paths, &1.id), &1.path, branch}),
            self(),
            keep_on_exit: true
          )

        send(test_pid, {:registered, self(), result})

        receive do
          :stop -> :ok
        end
      end)

    ref = Process.monitor(owner)
    assert_receive {:registered, ^owner, :ok}, 10_000
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 10_000

    assert wait_until(fn ->
             Enum.all?(members, fn m ->
               kept_owner(Map.fetch!(paths, m.id)) == {:ok, nil}
             end)
           end)
  end

  defp kept_owner(path), do: WorktreeManager.kept_registration_owner(path)

  defp ensure_ets_table(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [:set, :named_table, :public])
    end
  end

  defp unique, do: :erlang.unique_integer([:positive])
  defp unique_agent_id, do: 9_000_000 + :erlang.unique_integer([:positive])

  defp wait_until(fun, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline, timeout, 1)
  end

  defp do_wait_until(fun, deadline, timeout, interval) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("condition not met within #{timeout}ms")

      true ->
        beat = min(interval, 15)
        Process.sleep(beat)
        do_wait_until(fun, deadline, timeout, beat * 2)
    end
  end
end
