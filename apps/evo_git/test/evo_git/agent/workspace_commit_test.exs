defmodule EvoGit.Agent.WorkspaceCommitTest do
  @moduledoc """
  End-to-end pin of a WORKSPACE run's commit + report path (`docs/workspace-model.md`
  §3), driven with REAL git repositories and no network, store or LLM:
    * `EvoGit.AgentScheduler.WorkspaceDispatch.commit_pending_members/0` commits
      ONE member worktree at a time, in THAT member's own repository, on the ONE
      branch name every member was checked out on, and records the per-member
      shas (`Process`: `:workspace_member_commits`) plus the PRIMARY member's
      worktree (`:workspace_primary_worktree`);
    * `EvoGit.Runtime.Helpers.workspace_report/4` turns that map into
      `repos: %{member_id => %{commit_sha, branch_name, base_sha}}` for EVERY
      member (an unchanged member keeps an entry with a `nil` branch), mirrors the
      PRIMARY member onto the top-level `commit_sha` / `branch_name`, and adds the
      `vct` entry;
    * a SECOND commit step over clean worktrees creates no commit — it reports
      each member's existing HEAD.
  `async: true`: every directory is a per-test `:tmp_dir` subdirectory, and all
  the facts live on the CALLING process's dictionary.
  """
  use ExUnit.Case, async: true

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Result
  alias EvoGit.AgentScheduler.WorkspaceDispatch
  alias EvoGit.Core.Workspace
  alias EvoGit.Runtime.Helpers

  @branch "evogit-agent-T1-A1"

  test "commits each changed member on the shared branch and reports them" do
    tmp_dir = scratch_dir!()
    alpha = init_repo!(Path.join(tmp_dir, "alpha"), "alpha")
    beta = init_repo!(Path.join(tmp_dir, "beta"), "beta")
    view = dir!(Path.join(tmp_dir, "view"))

    alpha_base = rev_parse!(alpha)
    beta_base = rev_parse!(beta)
    alpha_wt = member_worktree!(alpha, "alpha")
    beta_wt = member_worktree!(beta, "beta")

    # Both members have work of their own.
    File.write!(Path.join(alpha_wt, "alpha.txt"), "alpha change\n")
    File.write!(Path.join(beta_wt, "beta.txt"), "beta change\n")

    workspace = workspace_fixture([{"alpha", "primary", alpha}, {"beta", "member", beta}], view)
    install!(view, workspace, %{"alpha" => alpha_wt, "beta" => beta_wt})

    assert :ok = WorkspaceDispatch.commit_pending_members()

    alpha_head = rev_parse!(alpha_wt)
    beta_head = rev_parse!(beta_wt)
    refute alpha_head == alpha_base
    refute beta_head == beta_base
    refute alpha_head == beta_head

    # ONE commit per CHANGED member, inside each member's OWN repository, and the
    # SAME branch name in both.
    assert git!(alpha, ["rev-parse", "refs/heads/#{@branch}"]) == alpha_head
    assert git!(beta, ["rev-parse", "refs/heads/#{@branch}"]) == beta_head
    assert git!(alpha, ["log", "-1", "--format=%s", @branch]) == "Agent: auto-commit fallback"
    assert git!(beta, ["log", "-1", "--format=%s", @branch]) == "Agent: auto-commit fallback"

    assert Process.get(:workspace_member_commits) == %{
             "alpha" => alpha_head,
             "beta" => beta_head
           }

    assert Process.get(:workspace_primary_worktree) == alpha_wt

    result = %Result{
      result: "workspace work",
      commit_sha: alpha_head,
      branch: @branch,
      member_commits: Process.get(:workspace_member_commits)
    }

    assert {:ok, report} =
             Helpers.workspace_report(
               result,
               workspace,
               %{"alpha" => alpha_base, "beta" => beta_base}
             )

    # Every member appears, each with its own commit on the SHARED branch name.
    assert Map.keys(report.repos) |> Enum.sort() == ["alpha", "beta"]

    assert report.repos["alpha"] == %{
             commit_sha: alpha_head,
             branch_name: @branch,
             base_sha: alpha_base
           }

    assert report.repos["beta"] == %{
             commit_sha: beta_head,
             branch_name: @branch,
             base_sha: beta_base
           }

    # The PRIMARY member is mirrored onto the top-level fields and the result.
    assert report.commit_sha == alpha_head
    assert report.branch_name == @branch
    assert report.result == "workspace work"
    # The workspace's own context-commit entry rides along (best effort).
    assert %{point: "vct:///workspaces/demo"} = report.vct
  end

  test "an unchanged member keeps an entry with a nil branch and its base sha" do
    tmp_dir = scratch_dir!()
    alpha = init_repo!(Path.join(tmp_dir, "alpha"), "alpha")
    beta = init_repo!(Path.join(tmp_dir, "beta"), "beta")
    view = dir!(Path.join(tmp_dir, "view"))

    alpha_base = rev_parse!(alpha)
    beta_base = rev_parse!(beta)
    alpha_wt = member_worktree!(alpha, "alpha")
    beta_wt = member_worktree!(beta, "beta")

    # ONLY alpha changes.
    File.write!(Path.join(alpha_wt, "alpha.txt"), "alpha change\n")

    workspace = workspace_fixture([{"alpha", "primary", alpha}, {"beta", "member", beta}], view)
    install!(view, workspace, %{"alpha" => alpha_wt, "beta" => beta_wt})

    assert :ok = WorkspaceDispatch.commit_pending_members()
    alpha_head = rev_parse!(alpha_wt)
    refute alpha_head == alpha_base

    result = %Result{
      result: "alpha only",
      commit_sha: alpha_head,
      branch: @branch,
      member_commits: Process.get(:workspace_member_commits)
    }

    assert {:ok, report} =
             Helpers.workspace_report(
               result,
               workspace,
               %{"alpha" => alpha_base, "beta" => beta_base}
             )

    assert report.repos["alpha"].branch_name == @branch
    # The untouched member reports its base sha and NO branch — it was never
    # committed, and no branch was fabricated for it.
    assert report.repos["beta"] == %{
             commit_sha: beta_base,
             branch_name: nil,
             base_sha: beta_base
           }

    assert report.commit_sha == alpha_head
    assert report.branch_name == @branch
  end

  test "a second commit step over clean worktrees creates no commit" do
    tmp_dir = scratch_dir!()
    alpha = init_repo!(Path.join(tmp_dir, "alpha"), "alpha")
    view = dir!(Path.join(tmp_dir, "view"))
    alpha_wt = member_worktree!(alpha, "alpha")
    File.write!(Path.join(alpha_wt, "alpha.txt"), "alpha change\n")

    workspace = workspace_fixture([{"alpha", "primary", alpha}], view)
    install!(view, workspace, %{"alpha" => alpha_wt})

    assert :ok = WorkspaceDispatch.commit_pending_members()
    first = rev_parse!(alpha_wt)
    assert Process.get(:workspace_member_commits) == %{"alpha" => first}

    # Nothing left to commit: the shas are stable, no second commit appears.
    assert :ok = WorkspaceDispatch.commit_pending_members()
    assert rev_parse!(alpha_wt) == first
    assert Process.get(:workspace_member_commits) == %{"alpha" => first}
    assert git!(alpha, ["rev-list", "--count", @branch]) == "2"
  end

  # --- Fixtures ---

  # One per-test scratch directory OUTSIDE the project checkout: a directory
  # inside it (ExUnit's `:tmp_dir` lives under `apps/evo_git/tmp`) would make any
  # `git` call walk up to the checkout's own repository.
  defp scratch_dir! do
    dir =
      Path.join(
        System.tmp_dir!(),
        "evogit_workspace_commit_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # Installs the process-dictionary facts a workspace agent's process carries:
  # its cwd is the WORKSPACE directory, never a member repository.
  defp install!(view, %Workspace{} = workspace, member_worktrees) do
    Process.put(:repo_path, view)
    Process.put(:workspace, Workspace.to_map(workspace))
    Process.put(:member_worktrees, member_worktrees)

    on_exit(fn ->
      for key <- [
            :repo_path,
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

  # `[{"<id>", "<role>", "<member repo path>"}]` → the workspace struct the
  # runtime and `workspace_report/4` take.
  defp workspace_fixture(members, view) do
    %Workspace{
      point: "vct:///workspaces/demo",
      slug: "demo",
      name: "Demo",
      description: "two member repositories",
      path: view,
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

  # ONE member WORKTREE of `repo`, checked out on the task's SHARED branch —
  # `WorkspaceWorktrees` produces exactly this shape.
  defp member_worktree!(repo, label) do
    path = Path.join(Path.dirname(repo), "#{label}-worktree")
    git!(repo, ["worktree", "add", "-b", @branch, path, "HEAD"])
    path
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

  defp dir!(path) do
    File.mkdir_p!(path)
    path
  end

  defp rev_parse!(path) do
    assert {:ok, sha} = Git.rev_parse(path)
    sha
  end

  defp git!(repo, args) do
    {out, code} =
      System.cmd("git", args, cd: repo, stderr_to_stdout: true, env: [{"LC_ALL", "C"}])

    assert code == 0, "git #{Enum.join(args, " ")} exited #{code}:\n#{out}"
    String.trim(out)
  end
end
