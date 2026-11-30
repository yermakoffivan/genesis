defmodule EvoGit.WorktreeMainHeadSafetyTest do
  @moduledoc """
  Full-lifecycle integration test pinning the main-HEAD safety guarantee for a
  WORKSPACE MEMBER repository: the member repo's MAIN working copy must stay on
  its original branch/HEAD with a clean working tree through the ENTIRE worktree
  lifecycle — worktree creation, agent assignment and preparation, agent commits
  INSIDE the worktree, the per-member workspace report, review pre-merge reads
  and worktree destruction.
  """

  # async: true — every test uses its OWN temp repos and a per-test-unique agent
  # id, so its rows in the shared named ETS tables (:evogit_agent_summary,
  # :evogit_sched_meta) collide with nothing and are never wiped (a whole-table
  # delete would destroy a concurrently running module's rows).
  use ExUnit.Case, async: true

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Result
  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Core.Workspace
  alias EvoGit.Review
  alias EvoGit.Runtime.Helpers

  defmodule DummyAgent do
    # The worktree pipeline never calls the agent module — this only needs to
    # exist so the %AgentSpec{} is well-formed.
  end

  # --------------------------------------------------------------------------
  # Setup / shared helpers
  # --------------------------------------------------------------------------

  setup do
    create_ets_if_missing(:evogit_agent_summary)
    create_ets_if_missing(:evogit_sched_meta)

    :ok
  end

  # --- ETS helpers (pattern from worktrees_test.exs) ---

  defp create_ets_if_missing(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [:set, :named_table, :public])
    end
  end

  # Creates a fresh temp git repo whose default branch is deterministically
  # `main` (git >= 2.28 `init -b`; the suite already pins git >= 2.38 for
  # `git merge-tree`), with two commits and a CLEAN tree. The `.genesis/`
  # runtime-artifacts dir is git-ignored from the start — exactly what Genesis
  # auto-writes into real repos (root .gitignore + the one it creates on
  # genesis), so the main copy's `git status` stays clean while worktrees live
  # under `.genesis/workers`. Returns the absolute repo path; cleaned up via
  # on_exit. Mirrors make_git_repo!/1 in runtime/helpers_test.exs.
  defp make_git_repo!(label) do
    dir =
      Path.expand(Path.join(System.tmp_dir!(), "evogit_mh_#{label}_#{System.unique_integer()}"))

    File.mkdir_p!(dir)
    {:ok, _} = Git.run(["init", "-b", "main"], dir)

    File.write!(Path.join(dir, ".gitignore"), ".genesis/\n")
    File.write!(Path.join(dir, "README.md"), "# #{label}\n")
    {:ok, _} = Git.add(dir, ".")
    {:ok, _} = Git.commit(dir, "Initial commit")

    File.write!(Path.join(dir, "lib.txt"), "one\n")
    {:ok, _} = Git.add(dir, "lib.txt")
    {:ok, _} = Git.commit(dir, "Second commit")

    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # Asserts the main working copy of `repo_dir` is untouched: same HEAD sha,
  # still on branch "main", clean working tree (`git status --porcelain` empty).
  defp assert_main_untouched(repo_dir, main_head_before) do
    assert {:ok, ^main_head_before} = Git.rev_parse(repo_dir)
    assert {:ok, "main"} = Git.current_branch(repo_dir)
    assert {:ok, ""} = Git.status(repo_dir)
  end

  # Registers a minimal agent (ETS rows) so Worktrees.assign_and_prepare_worktree/3
  # can derive the branch name and record the prepared commit — mirrors the
  # register_agent pattern in worktrees_test.exs. The agent's `repo_id` is the
  # MEMBER id, exactly like a member-scoped workspace subagent.
  defp register_agent(agent_id, repo_dir, base_sha) do
    spec = %AgentSpec{
      context_node: %ContextNode{path: "./", repo: repo_dir},
      phylo_node: %PhyloGraphNode{repo: repo_dir, base_commit: base_sha, current_commit: base_sha},
      agent_module: DummyAgent,
      objective: "test",
      repo_id: "member-b"
    }

    meta = %SchedMeta{id: agent_id, depth: 0, spec: spec, retries: 0, task_number: 1}

    agent_state = %AgentState{
      context_node: %ContextNode{path: "./", repo: repo_dir},
      llm_model: "test:model",
      max_retries: 3,
      max_depth: 8,
      repo_root: repo_dir,
      task_local_id: 1
    }

    Store.put_agent_state(agent_id, agent_state)
    Store.put_sched_meta(agent_id, meta)
  end

  # A two-member workspace: `member-a` (primary, untouched) and `member-b` (the
  # repository the agent works in). No physical VCT directory is needed — the
  # report only resolves MEMBER paths.
  defp workspace(primary_dir, member_dir) do
    %Workspace{
      point: "vct:///workspaces/main-head-safety",
      slug: "main-head-safety",
      name: "main-head-safety",
      members: [
        %Workspace.Member{id: "member-a", role: "primary", name: "member-a", path: primary_dir},
        %Workspace.Member{id: "member-b", role: "member", name: "member-b", path: member_dir}
      ]
    }
  end

  # ==========================================================================
  # Full lifecycle: a member's main copy never moves
  # ==========================================================================

  describe "workspace member main-HEAD safety through the worktree lifecycle" do
    test "main working copy stays on main with a clean tree from worktree create through review reads" do
      primary_dir = make_git_repo!("primary")
      member_dir = make_git_repo!("member")

      # The member main copy starts on `main` with a couple of commits and a
      # clean tree — the invariant we pin for the whole lifecycle.
      {:ok, main_head_before} = Git.rev_parse(member_dir)
      assert {:ok, "main"} = Git.current_branch(member_dir)
      assert {:ok, ""} = Git.status(member_dir)

      agent_id = :erlang.unique_integer([:positive])
      branch = "evogit-agent-T1-A1"
      wt_path = Path.join(Worktrees.workers_dir(member_dir), "worker_T1_A1")
      {:ok, base_sha} = Git.rev_parse(member_dir, "main")

      # ---- (a) worktree creation leaves the member main copy untouched ----
      assert {:ok, _} = Git.add_worktree(member_dir, wt_path, base_sha, branch)
      assert File.dir?(wt_path)
      assert_main_untouched(member_dir, main_head_before)

      # ---- (b) agent assignment + preparation leaves it untouched ----
      register_agent(agent_id, member_dir, base_sha)

      assert {:ok, ^base_sha} =
               Worktrees.assign_and_prepare_worktree(agent_id, wt_path, member_dir)

      # The agent's prepared commit is recorded on its (summary-only) state row,
      # and the WORKTREE — never the main copy — is the checkout that commit
      # lives in. Preparation no longer rewrites a phylo node onto the worktree:
      # the session owns `%EvoGit.Agent.State{repo_path: wt_path, current_commit: sha}`.
      assert {:ok, %AgentState{current_commit: ^base_sha}} = Store.get_agent_state(agent_id)
      assert {:ok, ^branch} = Git.current_branch(wt_path)
      assert {:ok, ^base_sha} = Git.rev_parse(wt_path)
      assert_main_untouched(member_dir, main_head_before)

      # ---- (b2) an agent commit INSIDE the worktree leaves it untouched ----
      File.write!(Path.join(wt_path, "agent_change.txt"), "agent work\n")
      {:ok, _} = Git.add(wt_path, "agent_change.txt")
      {:ok, _} = Git.commit(wt_path, "Agent change in member worktree")
      {:ok, agent_commit_sha} = Git.rev_parse(wt_path)
      refute agent_commit_sha == base_sha
      assert_main_untouched(member_dir, main_head_before)

      # ---- (c) the per-member workspace report creates ONE branch in the
      # CHANGED member without moving its main copy ----
      agent_output = %Result{
        commit_sha: nil,
        result: "agent summary",
        tag: nil,
        usage: nil,
        agent_count: 1,
        member_commits: %{"member-b" => agent_commit_sha}
      }

      assert {:ok, report} =
               Helpers.workspace_report(
                 agent_output,
                 workspace(primary_dir, member_dir),
                 %{"member-a" => main_head_before, "member-b" => base_sha},
                 task_id: "task-main-head-safety"
               )

      assert %{commit_sha: ^agent_commit_sha, branch_name: branch_name, base_sha: ^base_sha} =
               report.repos["member-b"]

      assert is_binary(branch_name)
      assert String.starts_with?(branch_name, "evogit-agent-")
      assert Git.branch_exists?(member_dir, branch_name)
      # An UNCHANGED member keeps its entry with no branch of its own.
      assert %{commit_sha: ^main_head_before, branch_name: nil} = report.repos["member-a"]
      assert_main_untouched(member_dir, main_head_before)

      # ---- (d) review pre-merge reads work while the main copy is still on
      # `main` — and the reads themselves leave it untouched ----
      assert {:ok, review_data} = Review.load_review_data(member_dir, branch_name)
      assert review_data.changed_files_count >= 1
      assert review_data.files != []
      assert Review.check_merge(member_dir, branch_name, "main") == {:ok, :clean}

      assert_main_untouched(member_dir, main_head_before)

      # ---- (e) worktree destruction leaves it untouched ----
      # Order matters: the dir must be gone FIRST, otherwise the branch is still
      # checked out in a LIVE worktree and `git branch -D` (rightly) refuses —
      # delete_branch_tolerant prunes the now-stale registration and retries.
      File.rm_rf!(wt_path)
      assert :ok = Worktrees.delete_branch_tolerant(member_dir, branch)
      {:ok, _} = Git.prune_worktrees(member_dir)
      refute File.dir?(wt_path)
      refute Git.branch_exists?(member_dir, branch)
      assert_main_untouched(member_dir, main_head_before)
    end
  end
end
