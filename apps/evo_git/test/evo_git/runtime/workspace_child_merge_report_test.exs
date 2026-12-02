defmodule EvoGit.Runtime.WorkspaceChildMergeReportTest do
  @moduledoc """
  End-to-end pin of the WORKSPACE CHILD-MERGE REPORT PATH (`docs/workspace-model.md`
  §3): a workspace ROOT agent whose SUBAGENT merged a commit into member A must
  end with a report entry `repos["a"]` naming THAT merged commit — not the
  member's base, not member B's commit, and not a commit the child never landed.

  Every step below is the REAL production path, driven against two temp member
  repositories with no LLM, network or store:

    1. the child commits inside member A's own repository (branch
       `evogit-agent-T1-A2`) — as a workspace subagent does;
    2. `EvoGit.AgentScheduler.WorkspaceMerge.merge_children/3` merges the child's
       per-member commit into the PARENT's member-A worktree (branch
       `evogit-agent-T1-A1`) and `record_member_commits/1` records the merged
       HEAD on the parent process;
    3. `EvoGit.AgentScheduler.WorkspaceDispatch.commit_pending_members/0` (the
       parent's auto-commit fallback) commits every tracked member worktree and
       overwrites `:workspace_member_commits` with the post-commit HEADs;
    4. `EvoGit.Agent.Completion.complete/4` rolls `:workspace_member_commits`
       into `%Result{}.member_commits` (the parent's completion step);
    5. `EvoGit.Runtime.Workspace.complete/3` projects the result into
       `repos: %{member_id => %{commit_sha, branch_name, base_sha}}`.

  The process-dictionary facts mirror what `EvoGit.Agent.Session.Setup` installs
  for a writable workspace run (`:workspace`, `:workspace_dir`,
  `:member_worktrees`, `:repo_path` = the agent's workspace directory).

  `async: false` — it seeds ONE row in the app-owned `:evogit_sched_meta` /
  `:evogit_agent_summary` ETS tables (under a per-test unique agent id, deleted
  on exit) so `Completion.complete/4` derives the real task-scoped branch name;
  all git work happens in per-test `System.tmp_dir!` repositories.
  """
  use ExUnit.Case, async: false

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Completion
  alias EvoGit.AgentScheduler.{AgentState, SchedMeta, WorkspaceDispatch, WorkspaceMerge}
  alias EvoGit.AgentSpec
  alias EvoGit.Core.{ContextNode, PhyloGraphNode}
  alias EvoGit.Core.Workspace
  alias EvoGit.Runtime.Workspace, as: WorkspaceRuntime
  alias EvoGit.TaskCommitGraph
  alias EvoGit.TaskInfo

  @branch "evogit-agent-T1-A1"
  @child_branch "evogit-agent-T1-A2"

  setup do
    tmp_dir = scratch_dir!()
    member_a = init_repo!(Path.join(tmp_dir, "member_a"), "member_a")
    member_b = init_repo!(Path.join(tmp_dir, "member_b"), "member_b")
    workspace_path = dir!(Path.join(tmp_dir, "workspace_path"))

    base_a = rev_parse!(member_a)
    base_b = rev_parse!(member_b)

    # The PARENT's member worktrees (shared branch T1-A1) and the CHILD's
    # (T1-A2) — one ordinary worktree per member, exactly the shape
    # `EvoGit.AgentScheduler.WorkspaceWorktrees` provisions.
    parent_a = worktree!(member_a, base_a, @branch, "parent_a")
    parent_b = worktree!(member_b, base_b, @branch, "parent_b")
    child_a = worktree!(member_a, base_a, @child_branch, "child_a")

    workspace =
      workspace_fixture([{"a", "primary", member_a}, {"b", "member", member_b}], workspace_path)

    %{
      tmp_dir: tmp_dir,
      workspace_path: workspace_path,
      member_a: member_a,
      member_b: member_b,
      parent_a: parent_a,
      parent_b: parent_b,
      child_a: child_a,
      base_a: base_a,
      base_b: base_b,
      workspace: workspace,
      # Captured BEFORE dispatch, exactly as `Runtime.Workspace.run/2` does — the
      # bases the report compares each member against.
      bases: WorkspaceRuntime.member_bases(workspace)
    }
  end

  test "a child commit merged into member A lands in the ROOT report", ctx do
    assert ctx.bases == %{"a" => ctx.base_a, "b" => ctx.base_b}

    # The child's ONLY change is in member A's repository.
    child_sha = commit_file!(ctx.child_a, "feature.txt", "from child\n")

    {report, merged_sha} =
      merge_and_report!(ctx, [
        child(0, "./a", @child_branch, %{"a" => child_sha})
      ])

    # Member A's report entry names the merge's HEAD, on the shared branch,
    # against the base.
    assert report.repos["a"] == %{
             commit_sha: merged_sha,
             branch_name: @branch,
             base_sha: ctx.base_a
           }

    # That merged commit IS the child's commit (fast-forward here) and is
    # reachable inside member A's OWN repository, carrying the child's file.
    assert merged_sha == child_sha
    assert git!(ctx.member_a, ["merge-base", "--is-ancestor", child_sha, merged_sha]) == ""
    assert git!(ctx.member_a, ["merge-base", "--is-ancestor", merged_sha, @branch]) == ""
    assert File.read!(Path.join(ctx.parent_a, "feature.txt")) == "from child\n"

    # Member B was never touched: its entry keeps the base and NO branch.
    assert report.repos["b"] == %{
             commit_sha: ctx.base_b,
             branch_name: nil,
             base_sha: ctx.base_b
           }

    assert rev_parse!(ctx.parent_b) == ctx.base_b
    refute File.exists?(Path.join(ctx.parent_b, "feature.txt"))

    # The primary member mirrors the top-level fields.
    assert report.commit_sha == merged_sha
    assert report.branch_name == @branch

    # The review projection (`TaskCommitGraph.member_entry/2`) reads the SAME
    # facts: member A is changed, member B is not.
    task = %TaskInfo{opts: [workspace: Workspace.to_map(ctx.workspace)], result: report}

    assert %{
             member_id: "a",
             changed?: true,
             commit_sha: ^merged_sha,
             branch_name: @branch,
             base_sha: base_a
           } = TaskCommitGraph.member_entry(task, "a")

    assert base_a == ctx.base_a

    member_b = TaskCommitGraph.member_entry(task, "b")
    refute member_b.changed?
    assert member_b.branch_name == nil
    assert member_b.commit_sha == ctx.base_b
  end

  test "a parent commit plus a child commit reports the MERGED head, child reachable", ctx do
    # The parent did its OWN work in member A first, so the child's commit can no
    # longer fast-forward: the merge creates a true merge commit.
    parent_sha = commit_file!(ctx.parent_a, "parent.txt", "from parent\n")
    child_sha = commit_file!(ctx.child_a, "feature.txt", "from child\n")
    refute parent_sha == child_sha

    {report, merged_sha} =
      merge_and_report!(ctx, [
        child(0, "./a", @child_branch, %{"a" => child_sha})
      ])

    # The report names the merge's HEAD (neither the child's nor the parent's
    # pre-merge commit), and the child's work is an ancestor of it.
    refute merged_sha == child_sha
    refute merged_sha == parent_sha

    assert report.repos["a"] == %{
             commit_sha: merged_sha,
             branch_name: @branch,
             base_sha: ctx.base_a
           }

    assert git!(ctx.member_a, ["merge-base", "--is-ancestor", child_sha, merged_sha]) == ""
    assert git!(ctx.member_a, ["merge-base", "--is-ancestor", parent_sha, merged_sha]) == ""
    assert git!(ctx.member_a, ["merge-base", "--is-ancestor", merged_sha, @branch]) == ""

    # Both parents' files coexist in the merged worktree; member B is untouched.
    assert File.read!(Path.join(ctx.parent_a, "feature.txt")) == "from child\n"
    assert File.read!(Path.join(ctx.parent_a, "parent.txt")) == "from parent\n"
    assert rev_parse!(ctx.parent_b) == ctx.base_b

    assert report.repos["b"] == %{
             commit_sha: ctx.base_b,
             branch_name: nil,
             base_sha: ctx.base_b
           }
  end

  # --- The real chain: merge → auto-commit → completion → report ---

  defp merge_and_report!(ctx, children) do
    install!(ctx.workspace_path, ctx.workspace, %{"a" => ctx.parent_a, "b" => ctx.parent_b})

    # 1. The per-member merge of the child's commits into the parent's member
    #    worktree(s), recording the merged HEADs on the parent process.
    outcomes =
      WorkspaceMerge.merge_children(
        %{"a" => ctx.parent_a, "b" => ctx.parent_b},
        children,
        parent_node_path: "./"
      )

    assert Map.keys(outcomes) == ["a"]
    WorkspaceMerge.record_member_commits(outcomes)

    # 2. The parent's auto-commit fallback over EVERY tracked member worktree.
    assert :ok = WorkspaceDispatch.commit_pending_members()

    merged_sha = rev_parse!(ctx.parent_a)
    assert Process.get(:workspace_member_commits) == %{"a" => merged_sha, "b" => ctx.base_b}

    # 3. The parent's completion rolls the per-member map into its Result.
    agent_id = register_agent!(1, 1)
    result = Completion.complete(agent_id, "child work merged", merged_sha)

    assert result.member_commits == %{"a" => merged_sha, "b" => ctx.base_b}
    assert result.branch == @branch

    # 4. The report step projects the result into `repos`.
    assert {:ok, report} = WorkspaceRuntime.complete(result, ctx.bases, workspace: ctx.workspace)

    {report, merged_sha}
  end

  # --- Fixtures ---

  # Installs the process-dictionary facts a writable workspace run carries (the
  # shape `EvoGit.Agent.Session.Setup` puts on the agent process).
  defp install!(workspace_path, %Workspace{} = workspace, member_worktrees) do
    Process.put(:repo_path, workspace_path)
    Process.put(:workspace_dir, workspace_path)
    Process.put(:workspace, Workspace.to_map(workspace))
    Process.put(:member_worktrees, member_worktrees)

    on_exit(fn ->
      for key <- [
            :repo_path,
            :workspace_dir,
            :workspace,
            :member_worktrees,
            :workspace_primary_worktree,
            :workspace_member_commits
          ] do
        Process.delete(key)
      end
    end)

    :ok
  end

  # Registers one agent in the scheduler ETS tables so `Completion.complete/4`
  # derives the REAL task-scoped branch name (`evogit-agent-T<task>-A<local>`).
  # PRODUCTION-shaped structs: concurrent scheduler scans pattern-match
  # `%SchedMeta{}` / `%AgentState{}`, so a bare map would crash them.
  defp register_agent!(task_number, task_local_id) do
    agent_id = System.unique_integer([:positive])
    repo = Path.join(System.tmp_dir!(), "evogit_workspace_child_merge_meta")
    context_node = %ContextNode{path: "./", repo: repo}

    :ets.insert(
      :evogit_sched_meta,
      {agent_id,
       %SchedMeta{
         id: agent_id,
         depth: 0,
         spec: %AgentSpec{
           context_node: context_node,
           phylo_node: %PhyloGraphNode{repo: repo, base_commit: "abc", current_commit: "abc"},
           agent_module: nil,
           objective: "workspace child-merge report fixture"
         },
         task_id: "workspace-child-merge-report",
         task_number: task_number
       }}
    )

    :ets.insert(
      :evogit_agent_summary,
      {agent_id,
       %AgentState{
         context_node: context_node,
         llm_model: "test:model",
         max_retries: 3,
         max_depth: 8,
         task_local_id: task_local_id
       }}
    )

    on_exit(fn ->
      :ets.delete(:evogit_sched_meta, agent_id)
      :ets.delete(:evogit_agent_summary, agent_id)
    end)

    agent_id
  end

  defp child(index, node_path, branch, member_commits) do
    %{
      index: index,
      node_path: node_path,
      agent_module: nil,
      objective: "child objective",
      branch: branch,
      member_commits: member_commits
    }
  end

  # `[{"<id>", "<role>", "<member repo path>"}]` → the workspace struct.
  defp workspace_fixture(members, workspace_path) do
    %Workspace{
      point: "vct:///workspaces/child-merge-demo",
      slug: "child-merge-demo",
      name: "Child Merge Demo",
      description: "two member repositories",
      path: workspace_path,
      members:
        Enum.map(members, fn {id, role, path} ->
          %Workspace.Member{
            id: id,
            role: role,
            name: String.capitalize(id),
            path: path,
            point: "vct:///projects/#{id}"
          }
        end)
    }
  end

  # One per-test scratch directory OUTSIDE the project checkout (`ExUnit`'s
  # `:tmp_dir` lives under `apps/evo_git/tmp`, where a `git` call would walk up
  # to the checkout's own repository).
  defp scratch_dir! do
    dir =
      Path.join(
        System.tmp_dir!(),
        "evogit_ws_child_merge_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp init_repo!(path, label) do
    dir!(path)
    assert {:ok, _} = Git.init(path)
    assert {:ok, _} = Git.run(["config", "user.email", "test@example.com"], path)
    assert {:ok, _} = Git.run(["config", "user.name", "Test User"], path)
    File.write!(Path.join(path, "README.md"), "# #{label}\n")
    assert {:ok, _} = Git.add(path, "README.md")
    assert {:ok, _} = Git.commit(path, "initial")
    path
  end

  defp worktree!(repo, base_sha, branch, name) do
    path = Path.join([Path.dirname(repo), "worktrees", name])
    File.mkdir_p!(Path.dirname(path))
    {:ok, _output} = Git.add_worktree(repo, path, base_sha, branch)
    path
  end

  defp dir!(path) do
    File.mkdir_p!(path)
    path
  end

  defp rev_parse!(path) do
    assert {:ok, sha} = Git.rev_parse(path)
    sha
  end

  defp commit_file!(worktree, file, content) do
    File.write!(Path.join(worktree, file), content)
    assert {:ok, _} = Git.add(worktree, file)
    assert {:ok, _} = Git.commit(worktree, "child edit #{file}")
    rev_parse!(worktree)
  end

  defp git!(repo, args) do
    {out, code} =
      System.cmd("git", args, cd: repo, stderr_to_stdout: true, env: [{"LC_ALL", "C"}])

    assert code == 0, "git #{Enum.join(args, " ")} exited #{code}:\n#{out}"
    String.trim(out)
  end
end
