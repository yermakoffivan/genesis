defmodule EvoGit.Agent.RunnerAutoCommitTest do
  @moduledoc """
  Regression tests for the `commit_sha` ordering fix around the auto-commit
  fallback.

  `EvoGit.Agent.Session.Worker.run/3` runs the exchange in a `try` whose `after`
  calls `EvoGit.AgentScheduler.Dispatch.commit_pending_in_worktree/0` (a
  best-effort `git add --all` + `git commit -m "Agent: auto-commit fallback"`).
  That `after` block may create the ONLY commit of a run, while
  `Result.commit_sha` was captured earlier — inside `do_complete/2`, BEFORE the
  fallback committed. The worker passes the outcome through
  `EvoGit.Agent.Runner.refresh_commit_sha/1` AFTER the fallback ran, so
  the reported sha points at the post-fallback worktree HEAD and
  `Runtime.Helpers.merge_and_report/3,4` (which treats "final == live HEAD" as
  "no changes") still produces a reviewable `genesis/agent_*` branch.

  These tests drive `refresh_commit_sha/1` and the real auto-commit fallback
  against temporary git repositories. `async: true` — every assertion is
  process-local (`Process.get/put(:repo_path | :repo_less)` in the test process)
  or scoped to a per-test temp repo path, which is the only cross-process write
  (`EvoGit.GitEnv`'s per-repo-path identity memo), mirroring
  `commit_graph_test.exs`.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Result
  alias EvoGit.Agent.Runner
  alias EvoGit.AgentScheduler.Dispatch
  alias EvoGit.Runtime.Helpers

  setup do
    # The pdict is per-test-process and dies with it; delete defensively so an
    # accidental carry-over from a helper can never leak into another test.
    Process.delete(:repo_path)
    Process.delete(:repo_less)
    Process.delete(:workspace)
    Process.delete(:member_worktrees)
    Process.delete(:workspace_primary_worktree)
    Process.delete(:workspace_member_commits)

    repo = new_repo!()
    on_exit(fn -> File.rm_rf!(repo) end)
    {:ok, repo: repo}
  end

  # ---------------------------------------------------------------------------
  # (a) refresh after the auto-commit fallback
  # ---------------------------------------------------------------------------

  test "refresh_commit_sha/1 picks up the fallback commit's HEAD", %{repo: repo} do
    pre_sha = git!(repo, ["rev-parse", "HEAD"])

    # The agent left work uncommitted; only the fallback will commit it.
    File.write!(Path.join(repo, "work.txt"), "work\n")

    Process.put(:repo_path, repo)
    assert :ok = Dispatch.commit_pending_in_worktree()

    refreshed = Runner.refresh_commit_sha(%Result{result: "done", commit_sha: pre_sha})
    head = git!(repo, ["rev-parse", "HEAD"])

    assert %Result{} = refreshed
    assert refreshed.result == "done"
    assert refreshed.commit_sha == head
    refute refreshed.commit_sha == pre_sha

    # A second refresh is a fixed point (HEAD has not moved again).
    assert Runner.refresh_commit_sha(refreshed) == refreshed
  end

  # ---------------------------------------------------------------------------
  # (b) repo-less guard
  # ---------------------------------------------------------------------------

  test "repo-less agents are returned completely unchanged", %{repo: repo} do
    # Even with a REAL git repo installed as :repo_path, the repo-less flag must
    # short-circuit before any git call.
    Process.put(:repo_path, repo)
    Process.put(:repo_less, true)

    result = %Result{result: "x", commit_sha: "deadbeef"}

    assert Runner.refresh_commit_sha(result) == result
    assert Runner.refresh_commit_sha(result).commit_sha == "deadbeef"

    wrapped = {:ok, result}
    assert Runner.refresh_commit_sha(wrapped) == wrapped
  end

  # ---------------------------------------------------------------------------
  # (b2) WORKSPACE runs: the workspace directory is never a repository
  # ---------------------------------------------------------------------------
  test "a workspace agent commits every member worktree and never the workspace dir",
       %{repo: repo} do
    # The agent's `:repo_path` is its WORKSPACE directory — a plain directory
    # of member symlinks, never a git repository.
    view = Path.join(System.tmp_dir!(), "evogit-ws-view-#{System.unique_integer([:positive])}")
    File.mkdir_p!(view)
    on_exit(fn -> File.rm_rf!(view) end)

    dirty_member = new_repo!("alpha")
    on_exit(fn -> File.rm_rf!(dirty_member) end)
    clean_member = new_repo!("beta")
    on_exit(fn -> File.rm_rf!(clean_member) end)

    clean_head = git!(clean_member, ["rev-parse", "HEAD"])
    File.write!(Path.join(dirty_member, "work.txt"), "work\n")

    Process.put(:repo_path, view)
    Process.put(:workspace, workspace_map("vct:///workspaces/demo", ["alpha", "beta"]))
    Process.put(:member_worktrees, %{"alpha" => dirty_member, "beta" => clean_member})

    assert :ok = Dispatch.commit_pending_in_worktree()

    dirty_head = git!(dirty_member, ["rev-parse", "HEAD"])
    refute dirty_head == clean_head
    # ONE commit per CHANGED member; a clean member keeps (and reports) its own
    # HEAD without a new commit.
    assert Process.get(:workspace_member_commits) == %{
             "alpha" => dirty_head,
             "beta" => clean_head
           }

    assert git!(clean_member, ["rev-parse", "HEAD"]) == clean_head
    # The PRIMARY member's worktree is the agent's HEAD from now on.
    assert Process.get(:workspace_primary_worktree) == dirty_member
    # Nothing was ever committed (or initialized) in the workspace directory.
    refute File.exists?(Path.join(view, ".git"))
    assert File.ls!(view) == []
    # The ordinary single-repo fallback is untouched by a workspace run: a repo
    # installed only as `:repo_path` receives no commit.
    assert {:ok, status} = Git.run(["status", "--porcelain"], repo)
    assert status == ""
  end

  test "a workspace agent's HEAD is its primary member's, never the view path", %{repo: repo} do
    # A REAL repository installed as `:repo_path` — a `rev-parse` there would
    # answer the wrong commit, which is exactly what the workspace HEAD rule
    # prevents.
    member = new_repo!("member")
    on_exit(fn -> File.rm_rf!(member) end)
    member_head = git!(member, ["rev-parse", "HEAD"])
    repo_head = git!(repo, ["rev-parse", "HEAD"])
    refute member_head == repo_head

    Process.put(:repo_path, repo)
    Process.put(:workspace, workspace_map("vct:///workspaces/demo", ["alpha"]))
    Process.put(:member_worktrees, %{"alpha" => member})
    Process.put(:workspace_primary_worktree, member)

    assert Runner.current_commit_sha() == {:ok, member_head}
    refreshed = Runner.refresh_commit_sha(%Result{result: "x", commit_sha: "deadbeef"})
    assert refreshed.commit_sha == member_head
  end

  test "a workspace agent with no readable member worktree keeps its sha untouched", %{
    repo: repo
  } do
    Process.put(:repo_path, repo)
    Process.put(:workspace, workspace_map("vct:///workspaces/demo", ["alpha"]))
    # The member worktree vanished (a purged/removed worktree): never fall back
    # to the ordinary `:repo_path` HEAD, answer :error instead.
    Process.put(:member_worktrees, %{"alpha" => Path.join(repo, "gone-worktree")})
    Process.put(:workspace_primary_worktree, Path.join(repo, "gone-worktree"))

    assert Runner.current_commit_sha() == :error
    result = %Result{result: "x", commit_sha: "deadbeef"}
    assert Runner.refresh_commit_sha(result) == result
  end

  # ---------------------------------------------------------------------------
  # (c) passthrough / no-raise
  # ---------------------------------------------------------------------------

  test "non-success shapes are returned byte-identical", %{repo: repo} do
    Process.put(:repo_path, repo)

    for input <- [
          {:error, :recovery_failed},
          {:error, {:x, 1}},
          nil,
          :ok,
          %{some: "map"},
          {:ok, :weird}
        ] do
      assert Runner.refresh_commit_sha(input) === input
    end
  end

  test "an unreadable :repo_path returns the input unchanged without raising", %{repo: repo} do
    result = %Result{result: "x", commit_sha: "abc"}

    Process.delete(:repo_path)
    assert Runner.refresh_commit_sha(result) == result

    Process.put(:repo_path, "")
    assert Runner.refresh_commit_sha(result) == result

    Process.put(:repo_path, nil)
    assert Runner.refresh_commit_sha(result) == result

    Process.put(
      :repo_path,
      Path.join(repo, "does-not-exist-#{System.unique_integer([:positive])}")
    )

    assert Runner.refresh_commit_sha(result) == result

    # A plain (non-git) directory is equally a no-op.
    plain =
      Path.join(System.tmp_dir!(), "evogit-runner-nongit-#{System.unique_integer([:positive])}")

    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)
    Process.put(:repo_path, plain)
    assert Runner.refresh_commit_sha(result) == result
  end

  # ---------------------------------------------------------------------------
  # (d) end-to-end reviewability
  # ---------------------------------------------------------------------------

  test "the refreshed result stays reviewable while the stale sha does not", %{repo: repo} do
    # The agent works in a WORKTREE while `merge_and_report/3` is given the repo
    # ROOT (whose base branch stays put) — the split that makes the stale sha a
    # bug in the first place.
    base_sha = git!(repo, ["rev-parse", "HEAD"])

    worktree =
      Path.join(System.tmp_dir!(), "evogit-runner-wt-#{System.unique_integer([:positive])}")

    git!(repo, ["worktree", "add", "-b", "evogit-agent-test", worktree, "HEAD"])
    on_exit(fn -> File.rm_rf!(worktree) end)

    File.write!(Path.join(worktree, "work.txt"), "work\n")
    Process.put(:repo_path, worktree)
    assert :ok = Dispatch.commit_pending_in_worktree()

    head_sha = git!(worktree, ["rev-parse", "HEAD"])
    refute head_sha == base_sha
    # The repo root is still on its base branch — it is NOT the worktree HEAD.
    assert git!(repo, ["rev-parse", "HEAD"]) == base_sha

    refreshed = Runner.refresh_commit_sha(%Result{result: "work", commit_sha: base_sha})
    assert refreshed.commit_sha == head_sha

    assert {:ok, report} = Helpers.merge_and_report(repo, refreshed, "evolve")
    refute Map.has_key?(report, :no_changes)
    assert is_binary(report.branch_name)
    assert String.starts_with?(report.branch_name, "genesis/agent_")
    assert report.repos["primary"].branch_name == report.branch_name
    assert report.repos["primary"].commit_sha == head_sha

    # CONTROL: the STALE pre-fallback sha equals the live repo-root HEAD, so
    # merge_and_report sees "no changes" — no branch, commit unreviewable.
    # This is exactly what the ordering fix prevents.
    stale = %Result{result: "work", commit_sha: base_sha}

    assert {:ok, control} = Helpers.merge_and_report(repo, stale, "evolve")
    assert control.no_changes == true
    assert control.branch_name == nil
    assert control.repos["primary"].branch_name == nil
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # The string-keyed workspace facts a live agent carries.
  defp workspace_map(point, member_ids) do
    members =
      member_ids
      |> Enum.with_index()
      |> Enum.map(fn {id, index} ->
        %{
          "id" => id,
          "role" => if(index == 0, do: "primary", else: "member"),
          "name" => id,
          "path" => "/nonexistent/members/#{id}",
          "point" => "vct:///projects/#{id}"
        }
      end)

    %{
      "point" => point,
      "slug" => point |> String.split("/", trim: true) |> List.last(),
      "name" => "demo",
      "description" => nil,
      "path" => "/nonexistent/vct/workspaces/demo",
      "members" => members
    }
  end

  # Fresh temp git repo with one committed README.md and a deterministic
  # repo-local commit identity.
  defp new_repo!(label \\ "") do
    repo =
      Path.join(
        System.tmp_dir!(),
        "evogit-runner-autocommit-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(repo)
    {:ok, _} = Git.init(repo)
    {:ok, _} = Git.run(["config", "user.email", "test@example.com"], repo)
    {:ok, _} = Git.run(["config", "user.name", "Test User"], repo)
    File.write!(Path.join(repo, "README.md"), "hello #{label}\n")
    {:ok, _} = Git.add(repo, "README.md")
    {:ok, _} = Git.commit(repo, "Initial commit")
    repo
  end

  defp git!(repo, args) do
    {out, code} =
      System.cmd("git", args, cd: repo, stderr_to_stdout: true, env: [{"LC_ALL", "C"}])

    assert code == 0, "git #{Enum.join(args, " ")} exited #{code}:\n#{out}"
    String.trim(out)
  end
end
