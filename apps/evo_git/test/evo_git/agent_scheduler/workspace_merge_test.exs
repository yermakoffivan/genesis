defmodule EvoGit.AgentScheduler.WorkspaceMergeTest do
  @moduledoc """
  Pins the PER-MEMBER collection of a WORKSPACE parent's subagent commits
  (`docs/workspace-model.md` §3): a child commits inside EACH MEMBER'S own
  repository, so the parent must merge member by member — one repository at a
  time — and report the merged HEADs for its own completion report.

  Every case runs REAL git against temp repositories: the parent and the child
  each own an ordinary worktree of the same member repository on their own
  branch, exactly the shape `EvoGit.AgentScheduler.WorktreeManager` provisions.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.ContextMerge.Report
  alias EvoGit.AgentScheduler.WorkspaceMerge

  setup %{tmp_dir: tmp_dir} do
    member_a = init_repo(Path.join(tmp_dir, "member_a"))
    member_b = init_repo(Path.join(tmp_dir, "member_b"))
    base_a = head!(member_a)
    base_b = head!(member_b)

    # The PARENT's member worktrees (branch T1-A1) and the CHILD's (T1-A2).
    parent_a = worktree!(member_a, base_a, "evogit-agent-T1-A1", "parent_a")
    parent_b = worktree!(member_b, base_b, "evogit-agent-T1-A1", "parent_b")
    child_a = worktree!(member_a, base_a, "evogit-agent-T1-A2", "child_a")
    child_b = worktree!(member_b, base_b, "evogit-agent-T1-A2", "child_b")

    %{
      member_worktrees: %{"a" => parent_a, "b" => parent_b},
      parent_a: parent_a,
      parent_b: parent_b,
      child_a: child_a,
      child_b: child_b,
      base_a: base_a,
      base_b: base_b
    }
  end

  describe "merge_children/3" do
    test "a child that edited ONE member lands there and nowhere else", %{
      member_worktrees: member_worktrees,
      parent_a: parent_a,
      parent_b: parent_b,
      child_a: child_a,
      base_b: base_b
    } do
      child_sha = commit_file!(child_a, "feature.txt", "from child\n")
      children = [child(child_sha, %{"a" => child_sha})]

      outcomes = WorkspaceMerge.merge_children(member_worktrees, children, parent_node_path: "./")

      # ONLY the changed member produced an outcome.
      assert Map.keys(outcomes) == ["a"]

      assert %{report: %Report{status: :clean}, head_sha: head_a, merged_branches: branches} =
               outcomes["a"]

      # Member A's PARENT worktree now contains the child's commit...
      assert File.read!(Path.join(parent_a, "feature.txt")) == "from child\n"
      assert head_a == head!(parent_a)
      refute head_a == base_b
      # ...while member B was never touched.
      refute File.exists?(Path.join(parent_b, "feature.txt"))
      assert head!(parent_b) == base_b
      # The landed child branch was cleaned up inside member A's repository.
      assert branches == ["evogit-agent-T1-A2"]
    end

    test "a member the child did not change is a no-op", %{
      member_worktrees: member_worktrees,
      child_a: child_a,
      parent_a: parent_a,
      parent_b: parent_b
    } do
      head_a = head!(parent_a)
      head_b = head!(parent_b)
      child_sha = commit_file!(child_a, "feature.txt", "from child\n")

      # The child's result records no commit for member `b` (`nil` is the
      # unchanged-member spelling used by `Agent.Completion`).
      outcomes =
        WorkspaceMerge.merge_children(member_worktrees, [
          child(child_sha, %{"a" => child_sha, "b" => nil})
        ])

      assert Map.keys(outcomes) == ["a"]
      assert head!(parent_a) != head_a
      assert head!(parent_b) == head_b
    end

    test "a genuine source conflict aborts that member and corrupts nothing", %{
      member_worktrees: member_worktrees,
      parent_a: parent_a,
      child_a: child_a
    } do
      child_sha = commit_file!(child_a, "README.md", "child version\n")
      commit_file!(parent_a, "README.md", "parent version\n")
      parent_head = head!(parent_a)

      outcomes =
        WorkspaceMerge.merge_children(member_worktrees, [child(child_sha, %{"a" => child_sha})])

      assert %{report: %Report{status: :conflict}, head_sha: nil, merged_branches: []} =
               outcomes["a"]

      # The parent's worktree is left clean at its OWN HEAD.
      assert head!(parent_a) == parent_head
      assert File.read!(Path.join(parent_a, "README.md")) == "parent version\n"
      assert {:ok, ""} = Git.status(parent_a)
    end

    test "a member with no tracked worktree is skipped, never merged elsewhere", %{
      member_worktrees: member_worktrees,
      child_a: child_a,
      parent_b: parent_b
    } do
      child_sha = commit_file!(child_a, "feature.txt", "from child\n")

      outcomes =
        WorkspaceMerge.merge_children(
          Map.delete(member_worktrees, "b"),
          [child(child_sha, %{"a" => child_sha, "b" => child_sha})]
        )

      assert Map.keys(outcomes) == ["a"]
      assert {:ok, ""} = Git.status(parent_b)
    end

    test "no changed child / a non-map worktree map answer nothing", _context do
      assert WorkspaceMerge.merge_children(%{}, [], []) == %{}
      assert WorkspaceMerge.merge_children(:garbage, [child("sha", %{"a" => "sha"})], []) == %{}
    end
  end

  describe "record_member_commits/1" do
    test "records the merged HEADs on the parent process, merged with earlier work", %{
      member_worktrees: member_worktrees,
      child_a: child_a,
      parent_a: parent_a
    } do
      on_exit(fn -> Process.delete(:workspace_member_commits) end)
      child_sha = commit_file!(child_a, "feature.txt", "from child\n")

      outcomes =
        WorkspaceMerge.merge_children(member_worktrees, [child(child_sha, %{"a" => child_sha})])

      head_a = head!(parent_a)

      # An earlier member commit of the parent's OWN work is never dropped.
      Process.put(:workspace_member_commits, %{"b" => "earlier"})

      assert WorkspaceMerge.record_member_commits(outcomes) == %{"a" => head_a}
      assert Process.get(:workspace_member_commits) == %{"a" => head_a, "b" => "earlier"}

      # Nothing merged → nothing recorded, the slot stays as it was.
      assert WorkspaceMerge.record_member_commits(%{}) == %{}
      assert WorkspaceMerge.record_member_commits(:garbage) == %{}
      assert Process.get(:workspace_member_commits) == %{"a" => head_a, "b" => "earlier"}
    end
  end

  describe "format_note/1" do
    test "names the member whose work was merged and is nil when nothing happened", %{
      member_worktrees: member_worktrees,
      child_a: child_a
    } do
      child_sha = commit_file!(child_a, "feature.txt", "from child\n")

      outcomes =
        WorkspaceMerge.merge_children(member_worktrees, [child(child_sha, %{"a" => child_sha})])

      note = WorkspaceMerge.format_note(outcomes)
      assert note =~ "merged PER MEMBER"
      assert note =~ "Member 'a':"

      assert WorkspaceMerge.format_note(%{}) == nil
      assert WorkspaceMerge.format_note(:garbage) == nil
    end
  end

  # --- Helpers ---

  defp child(sha, member_commits) do
    %{
      index: 0,
      node_path: "./a/src",
      agent_module: nil,
      objective: "child objective",
      branch: "evogit-agent-T1-A2",
      member_commits: member_commits,
      _sha: sha
    }
  end

  defp init_repo(root) do
    File.mkdir_p!(root)
    {:ok, _} = Git.init(root)
    File.write!(Path.join(root, "README.md"), "# #{Path.basename(root)}\n")
    {:ok, _} = Git.add(root, "README.md")
    {:ok, _} = Git.commit(root, "initial commit")
    root
  end

  defp worktree!(repo, base_sha, branch, name) do
    path = Path.join([Path.dirname(repo), "worktrees", name])
    File.mkdir_p!(Path.dirname(path))
    {:ok, _output} = Git.add_worktree(repo, path, base_sha, branch)
    path
  end

  defp head!(path) do
    {:ok, sha} = Git.rev_parse(path)
    sha
  end

  defp commit_file!(worktree, file, content) do
    File.write!(Path.join(worktree, file), content)
    {:ok, _} = Git.add(worktree, file)
    {:ok, _} = Git.commit(worktree, "child edit #{file}")
    head!(worktree)
  end
end
