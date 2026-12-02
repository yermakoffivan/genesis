defmodule EvoGit.AgentScheduler.WorkspaceDispatchTest do
  @moduledoc """
  Pins the EXECUTION seams of a WRITABLE WORKSPACE run in `agent_scheduler`
  (`docs/workspace-model.md` §3):

    * `%EvoGit.AgentSpec{workspace, workspace_view}` — promoted from the
      `:workspace` / `:workspace_view` opts, `nil` for every ordinary spec;
    * `EvoGit.AgentScheduler.SpawnFacts.build_dispatch_ctx/6` — a workspace spec
      appends the STRING-keyed workspace map, its private view directory, its
      `member_id => worktree_path` map and the primary member's worktree;
    * `EvoGit.AgentScheduler.Dispatch.resume_plan/5` — short-circuits to the plain
      first-attempt plan (no durable restore, no git call, no base);
    * `EvoGit.AgentScheduler.Dispatch.resolve_agent_repo_root/2` — a workspace
      spec resolves to the workspace's PHYSICAL directory (one level above the
      members), never to a member's repo root;
    * `EvoGit.AgentScheduler.WorkspaceDispatch.put_facts/4` — the member
      worktrees, the view directory and the primary member's worktree a
      workspace dispatch records on `%SchedMeta{}`;
    * `commit_pending_members/0` / `Dispatch.commit_pending_in_worktree/0` — the
      auto-commit fallback commits EVERY changed member repository (never the
      view directory), and a non-workspace run keeps its single-worktree path.

  No scheduler, no ETS and no LLM is needed: the fact builders are pure over the
  spec/meta/plan they are handed, and the two commit cases use real git
  repositories under the per-test `tmp_dir`.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.Dispatch
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.SpawnFacts
  alias EvoGit.AgentScheduler.WorkspaceDispatch
  alias EvoGit.AgentScheduler.WorkspaceWorktrees
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.Workspace

  @moduletag :tmp_dir

  defmodule DummyAgent do
    use EvoGit.Agent

    def available_tools, do: []
  end

  @physical_dir "/home/user/vct-workspaces/demo"
  @point "vct:///workspaces/demo"

  defp workspace(extra \\ %{}) do
    Map.merge(
      %Workspace{
        point: @point,
        slug: "demo",
        name: "Demo",
        path: @physical_dir,
        members: [
          %Workspace.Member{
            id: "alpha",
            role: "primary",
            name: "alpha",
            path: "/home/user/repos/alpha",
            point: "vct:///projects/alpha"
          },
          %Workspace.Member{
            id: "beta",
            role: "member",
            name: "beta",
            path: "/home/user/repos/beta",
            point: nil
          }
        ]
      },
      extra
    )
  end

  defp workspace_map(extra \\ %{}), do: workspace(extra) |> Workspace.to_map()

  defp workspace_spec(extra_opts \\ []) do
    AgentSpec.new(
      %ContextNode{path: "./", repo: @physical_dir},
      nil,
      DummyAgent,
      "workspace objective",
      [workspace: workspace_map(), workspace_point: @point, vct_point: @point] ++ extra_opts
    )
  end

  defp plain_spec do
    AgentSpec.new(
      %ContextNode{path: "./", repo: "/tmp/repo"},
      nil,
      DummyAgent,
      "x",
      []
    )
  end

  defp meta(spec, extra \\ []) do
    %SchedMeta{
      id: Keyword.get(extra, :id, 8_100_001),
      depth: 0,
      spec: spec,
      retries: Keyword.get(extra, :retries, 0),
      task_number: 7,
      task_id: "workspace-task",
      member_worktrees: Keyword.get(extra, :member_worktrees, %{}),
      workspace_view: Keyword.get(extra, :workspace_view)
    }
  end

  describe "EvoGit.AgentSpec workspace facts" do
    test "default to nil, and a :workspace opt is promoted to the struct" do
      assert plain_spec().workspace == nil
      assert plain_spec().workspace_view == nil

      spec = workspace_spec(workspace_view: "/tmp/view")
      assert %Workspace{} = spec.workspace
      assert spec.workspace.point == @point
      assert Workspace.member_ids(spec.workspace) == ["alpha", "beta"]
      assert spec.workspace_view == "/tmp/view"
      # The opt stays readable for the dispatch seam that accepts either channel.
      assert Workspace.from_opts(Keyword.get(spec.opts, :workspace)).point == @point
    end

    test "a garbage :workspace opt keeps the struct nil (never a half-built run)" do
      spec =
        AgentSpec.new(%ContextNode{path: "./", repo: "/tmp/repo"}, nil, DummyAgent, "x",
          workspace: "not-a-workspace"
        )

      assert spec.workspace == nil
    end
  end

  describe "SpawnFacts.build_dispatch_ctx/6 for a workspace run" do
    test "appends the workspace map, view dir, member worktrees and primary worktree" do
      spec = workspace_spec()
      member_worktrees = WorkspaceWorktrees.paths(workspace(), meta(spec), 3)
      view = planned_view(meta(spec), workspace(), 3)
      meta = meta(spec, member_worktrees: member_worktrees, workspace_view: view)
      plan = Dispatch.resume_plan(meta.id, spec, meta, @physical_dir, 0)

      ctx =
        SpawnFacts.build_dispatch_ctx(
          meta.id,
          meta,
          %{task_local_id: 3},
          plan,
          @physical_dir,
          view
        )

      # The STRING-keyed map is what the prompt/context and tool layers read.
      assert Keyword.get(ctx, :workspace) == workspace_map()
      assert Keyword.get(ctx, :workspace_view) == view
      assert Keyword.get(ctx, :member_worktrees) == member_worktrees

      assert Keyword.get(ctx, :member_worktrees) == %{
               "alpha" => "/home/user/repos/alpha/.genesis/workers/worker_T7_A3",
               "beta" => "/home/user/repos/beta/.genesis/workers/worker_T7_A3"
             }

      # The primary member's worktree is the single-repo consumers' value.
      assert Keyword.get(ctx, :workspace_primary_worktree) ==
               "/home/user/repos/alpha/.genesis/workers/worker_T7_A3"

      assert Keyword.get(ctx, :vct_point) == @point
      # A workspace run is NOT repo-less: those ctx keys stay absent.
      refute Keyword.has_key?(ctx, :repo_less)
      refute Keyword.has_key?(ctx, :repo_less_repo_path)
      # No temporal anchor of its own: no base commit, no durable restore.
      assert Keyword.get(ctx, :base_commit) == nil
      assert Keyword.get(ctx, :restore_agent_state) == false
      assert Keyword.get(ctx, :persistent_state) == false
    end

    test "an ORDINARY spec's ctx carries none of the workspace keys" do
      spec = plain_spec()
      meta = meta(spec)
      plan = Dispatch.resume_plan(meta.id, spec, meta, "/tmp/repo", 0)

      ctx =
        SpawnFacts.build_dispatch_ctx(
          meta.id,
          meta,
          %{task_local_id: 3},
          plan,
          "/tmp/repo",
          "/tmp/repo/.genesis/workers/worker_T7_A3"
        )

      for key <- [:workspace, :workspace_view, :member_worktrees, :workspace_primary_worktree] do
        refute Keyword.has_key?(ctx, key),
               "expected #{inspect(key)} to be ABSENT for an ordinary single-repo agent"
      end
    end
  end

  describe "Dispatch.resume_plan/5 for a workspace run" do
    test "short-circuits to the plain first-attempt plan (no restore, no base)" do
      # Even with resume facts and a crash retry present, a workspace run plans
      # as a first attempt: no durable restore and no git verification.
      spec =
        workspace_spec(
          pause_commit: "deadbeefdeadbeef",
          resume_current_commit: "cafebabecafebabe",
          resume_branch: "evogit-agent-T7-A3"
        )

      meta = meta(spec, retries: 2, crash_commit: "0123456789abcdef")

      plan = Dispatch.resume_plan(meta.id, spec, meta, @physical_dir, 2)

      assert plan.spec == spec
      assert plan.meta == meta
      assert plan.worktree_resume_from == nil
      assert plan.persistent_state == false
      assert plan.restore_agent_state == false
      assert plan.resume_kind == nil
      assert plan.branch == nil
    end
  end

  describe "Dispatch.resolve_agent_repo_root/2" do
    test "a workspace spec resolves to the workspace's PHYSICAL directory" do
      # One directory ABOVE every member repository — never a member root.
      assert Dispatch.resolve_agent_repo_root(workspace_spec(), nil) == @physical_dir
    end

    test "a workspace with no materialized directory falls back to the context repo" do
      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: "/tmp/fallback-workspace"},
          nil,
          DummyAgent,
          "workspace objective",
          workspace: workspace_map(%{path: nil})
        )

      assert Dispatch.resolve_agent_repo_root(spec, nil) == "/tmp/fallback-workspace"
    end

    test "an ordinary spec keeps the pre-existing repo-root derivation" do
      # A subagent's phylo node carries its WORKTREE path; the repo root is the
      # literal `/.genesis/workers/` split, never the workspace arm.
      worktree = "/tmp/repo/.genesis/workers/worker_T7_A3"

      phylo = %EvoGit.Core.PhyloGraphNode{
        repo: worktree,
        base_commit: "abc",
        current_commit: "abc"
      }

      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: worktree},
          phylo,
          DummyAgent,
          "x",
          []
        )

      assert Dispatch.resolve_agent_repo_root(spec, nil) == "/tmp/repo"
    end
  end

  describe "WorkspaceDispatch.put_facts/4" do
    test "records the member worktrees, the planned workspace dir and the primary worktree" do
      spec = workspace_spec()
      meta = meta(spec)
      view = planned_view(meta, workspace(), 3)

      assert {recorded, worktree} = WorkspaceDispatch.put_facts(meta, spec, 3, "/view/fallback")

      assert recorded.member_worktrees == %{
               "alpha" => "/home/user/repos/alpha/.genesis/workers/worker_T7_A3",
               "beta" => "/home/user/repos/beta/.genesis/workers/worker_T7_A3"
             }

      assert recorded.workspace_view == view
      # `worktree` names the PRIMARY member's worktree, and is what a dispatch
      # persists for the single-repo consumers.
      assert worktree == "/home/user/repos/alpha/.genesis/workers/worker_T7_A3"
      assert recorded.worktree == worktree
    end

    test "the planned workspace dir is a PURE computation: nothing is created on disk" do
      spec = workspace_spec()
      meta = meta(spec)
      planned = planned_view(meta, workspace(), 3)

      # Same meta / task_local_id / workspace on every call, and the one
      # implementation answers the same path.
      assert WorkspaceDispatch.view_path(meta, 3) == planned
      refute File.exists?(planned)

      assert {recorded, _worktree} = WorkspaceDispatch.put_facts(meta, spec, 3, "/unused")

      assert recorded.workspace_view == planned
      assert WorkspaceDispatch.view_path(recorded, 3) == planned

      # Recording the fact runs NO I/O: the worktree (and its `workspaces/`
      # child) are created later by the session's workspace arm.
      refute File.exists?(planned)
      refute File.exists?(Path.dirname(planned))

      # Defensive: a meta whose spec carries no workspace facts answers the bare
      # worktree path, never a `workspaces/` child of it.
      plain = meta(plain_spec())

      assert WorkspaceDispatch.view_path(plain, 3) ==
               Path.join([EvoGit.VCT.root_dir(), ".genesis", "workers", "worker_T7_A3"])
    end

    test "a non-workspace spec gets its meta and worktree back unchanged" do
      spec = plain_spec()
      meta = meta(spec)
      ordinary_worktree = "/tmp/repo/.genesis/workers/worker_T7_A3"

      assert {^meta, ^ordinary_worktree} =
               WorkspaceDispatch.put_facts(meta, spec, 3, ordinary_worktree)

      assert meta.member_worktrees == %{}
      assert meta.workspace_view == nil
    end
  end

  describe "commit_pending_members/0" do
    test "answers :not_workspace when the process tracks no member worktree" do
      assert WorkspaceDispatch.commit_pending_members() == :not_workspace
    end

    test "commits EVERY changed member repository and records the per-member shas",
         %{tmp_dir: tmp} do
      alpha = init_dirty_repo!(tmp, "alpha")
      beta = init_dirty_repo!(tmp, "beta")

      Process.put(:member_worktrees, %{"alpha" => alpha, "beta" => beta})
      Process.put(:workspace, workspace_map())

      assert WorkspaceDispatch.commit_pending_members() == :ok

      commits = Process.get(:workspace_member_commits)
      assert Map.keys(commits) |> Enum.sort() == ["alpha", "beta"]

      for {member_id, worktree} <- [{"alpha", alpha}, {"beta", beta}] do
        sha = Map.fetch!(commits, member_id)
        assert is_binary(sha) and sha != ""
        # The commit happened IN that member's repository.
        assert {:ok, ^sha} = Git.rev_parse(worktree)
        assert {:ok, ""} = Git.status(worktree)
      end

      # The primary member's worktree is recorded for the single-repo readers.
      assert Process.get(:workspace_primary_worktree) == alpha
    end

    test "a clean member answers its HEAD sha without an extra commit", %{tmp_dir: tmp} do
      clean = init_clean_repo!(tmp, "clean")
      # Deliberately NO `:workspace` roster: the primary falls back to the
      # lexicographically first tracked worktree.
      Process.put(:member_worktrees, %{"solo" => clean})
      assert {:ok, head} = Git.rev_parse(clean)

      assert WorkspaceDispatch.commit_pending_members() == :ok
      assert Process.get(:workspace_member_commits) == %{"solo" => head}
    end
  end

  describe "Dispatch.commit_pending_in_worktree/0" do
    test "commits every tracked member worktree and answers :ok", %{tmp_dir: tmp} do
      alpha = init_dirty_repo!(tmp, "alpha")
      beta = init_dirty_repo!(tmp, "beta")
      Process.put(:member_worktrees, %{"alpha" => alpha, "beta" => beta})

      assert Dispatch.commit_pending_in_worktree() == :ok

      commits = Process.get(:workspace_member_commits)
      assert Map.keys(commits) |> Enum.sort() == ["alpha", "beta"]
      assert {:ok, ""} = Git.status(alpha)
      assert {:ok, ""} = Git.status(beta)
    end

    test "an ordinary single-repo run keeps the pre-existing behaviour", %{tmp_dir: tmp} do
      # No member worktrees tracked: the fallback commits `:repo_path`, exactly
      # as it always did.
      repo = init_dirty_repo!(tmp, "ordinary")
      {:ok, before} = Git.rev_parse(repo)
      Process.put(:repo_path, repo)

      assert Dispatch.commit_pending_in_worktree() == :ok

      assert {:ok, ""} = Git.status(repo)
      assert {:ok, after_sha} = Git.rev_parse(repo)
      refute after_sha == before
      refute Process.get(:workspace_member_commits)
    end
  end

  # --- fixtures ---

  # The PLANNED cwd of a workspace agent: the `workspaces/<slug>` directory of
  # its own VCT-root worktree, computed with NO I/O.
  defp planned_view(meta, workspace, task_local_id) do
    Path.join([
      EvoGit.VCT.root_dir(),
      ".genesis",
      "workers",
      "worker_T#{meta.task_number}_A#{task_local_id}",
      "workspaces",
      workspace.slug
    ])
  end

  # --- git fixtures ---

  # A real git repository with ONE uncommitted change (so the fallback has
  # something to commit) and no `.genesis/` bookkeeping.
  defp init_dirty_repo!(tmp, name) do
    repo = init_clean_repo!(tmp, name)
    File.write!(Path.join(repo, "work.txt"), "#{name} pending work\n")
    repo
  end

  defp init_clean_repo!(tmp, name) do
    repo = Path.join(tmp, name)
    File.mkdir_p!(repo)
    {:ok, _} = Git.init(repo)
    File.write!(Path.join(repo, "README.md"), "initial #{name}\n")
    {:ok, _} = Git.add(repo)
    {:ok, _} = Git.commit(repo, "initial")
    repo
  end
end
