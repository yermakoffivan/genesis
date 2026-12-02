defmodule EvoGit.AgentScheduler.WorkspaceDispatchTest do
  @moduledoc """
  Pins the EXECUTION seams of a WRITABLE WORKSPACE run in `agent_scheduler`
  (`docs/workspace-model.md` §3):

    * `%EvoGit.AgentSpec{workspace, workspace_dir}` — promoted from the
      `:workspace` / `:workspace_dir` opts, `nil` for every ordinary spec;
    * `EvoGit.AgentScheduler.SpawnFacts.build_dispatch_ctx/6` — a workspace spec
      appends the STRING-keyed workspace map, its private workspace directory,
      its `member_id => worktree_path` map and the primary member's worktree;
    * `EvoGit.AgentScheduler.Dispatch.resume_plan/5` — short-circuits to the plain
      first-attempt plan (no durable restore, no git call, no base);
    * `EvoGit.AgentScheduler.Dispatch.resolve_agent_repo_root/2` — a workspace
      spec resolves to the workspace's PHYSICAL directory (one level above the
      members), never to a member's repo root;
    * `EvoGit.AgentScheduler.WorkspaceDispatch.put_facts/4` — the member
      worktrees, the workspace directory and the primary member's worktree a
      workspace dispatch records on `%SchedMeta{}`;
    * `commit_pending_members/0` / `Dispatch.commit_pending_in_worktree/0` — the
      auto-commit fallback commits EVERY changed member repository (never the
      workspace directory), and a non-workspace run keeps its single-worktree
      path;
    * `commit_pending_context/0` — the workspace's OWN `CONTEXT.md` committed on
      the agent's branch in its worktree of the VCT root repository (only that
      file, `:not_workspace` for a plain process, and ONE warning plus `:ok` on
      every git failure).

  No scheduler, no ETS and no LLM is needed: the fact builders are pure over the
  spec/meta/plan they are handed, and the commit cases use real git
  repositories (and real linked worktrees) under the per-test `tmp_dir`.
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
  # The branch a workspace agent's VCT-root worktree is on.
  @vct_branch "evogit-agent-T9-A1"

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
      workspace_dir: Keyword.get(extra, :workspace_dir)
    }
  end

  describe "EvoGit.AgentSpec workspace facts" do
    test "default to nil, and a :workspace opt is promoted to the struct" do
      assert plain_spec().workspace == nil
      assert plain_spec().workspace_dir == nil

      spec = workspace_spec(workspace_dir: "/tmp/view")
      assert %Workspace{} = spec.workspace
      assert spec.workspace.point == @point
      assert Workspace.member_ids(spec.workspace) == ["alpha", "beta"]
      assert spec.workspace_dir == "/tmp/view"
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
    test "appends the workspace map, workspace dir, member worktrees and primary worktree" do
      spec = workspace_spec()
      member_worktrees = WorkspaceWorktrees.paths(workspace(), meta(spec), 3)
      view = planned_view(meta(spec), workspace(), 3)
      meta = meta(spec, member_worktrees: member_worktrees, workspace_dir: view)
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
      assert Keyword.get(ctx, :workspace_dir) == view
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

      for key <- [:workspace, :workspace_dir, :member_worktrees, :workspace_primary_worktree] do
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

      assert recorded.workspace_dir == view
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

      assert recorded.workspace_dir == planned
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
      assert meta.workspace_dir == nil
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

  describe "WorkspaceDispatch.commit_pending_context/0" do
    test "answers :not_workspace for a plain process carrying no workspace facts" do
      # No `:workspace`, no `:workspace_context_root`, no `:workspace_dir`.
      assert WorkspaceDispatch.commit_pending_context() == :not_workspace
      refute Process.get(:workspace_context_commit)
      refute Process.get(:workspace_vct_branch)
    end

    test "commits ONLY the workspace CONTEXT.md on the agent's VCT branch",
         %{tmp_dir: tmp} do
      fixture = init_vct_worktree!(tmp, "vct")
      Process.put(:workspace_context_root, fixture.dir)
      Process.put(:workspace, workspace_map())
      Process.put(:workspace_point, @point)

      # A MODIFIED workspace `CONTEXT.md` inside the agent's REAL worktree.
      File.write!(Path.join(fixture.dir, "CONTEXT.md"), "# Workspace demo\n\nedited\n")
      {:ok, before} = Git.rev_parse(fixture.worktree)

      assert WorkspaceDispatch.commit_pending_context() == :ok

      # The branch a `%Result{}` reports, and the new commit's sha.
      assert Process.get(:workspace_vct_branch) == @vct_branch

      commit = Process.get(:workspace_context_commit)
      assert is_binary(commit) and commit != ""
      assert commit != before

      # The worktree's HEAD IS that commit, on top of the previous one.
      assert {:ok, ^commit} = Git.rev_parse(fixture.worktree)
      assert {:ok, ^before} = Git.rev_parse(fixture.worktree, "HEAD^")

      # ONE file committed, and nothing else.
      assert {:ok, names} =
               Git.run(["show", "--name-only", "--pretty=format:", commit], fixture.worktree)

      assert String.split(names, "\n", trim: true) == ["workspaces/demo/CONTEXT.md"]

      # The repository's branch points at it, and the narrowed status is clean.
      assert {:ok, ^commit} = Git.rev_parse(fixture.repo, @vct_branch)
      assert {:ok, ""} = context_status(fixture.dir)
    end

    test "a clean CONTEXT.md records the branch but commits nothing", %{tmp_dir: tmp} do
      fixture = init_vct_worktree!(tmp, "vct-clean")
      Process.put(:workspace_context_root, fixture.dir)
      Process.put(:workspace, workspace_map())
      {:ok, before} = Git.rev_parse(fixture.worktree)

      assert WorkspaceDispatch.commit_pending_context() == :ok

      # The branch is recorded whenever the directory has its `CONTEXT.md`…
      assert Process.get(:workspace_vct_branch) == @vct_branch
      # …while an unchanged file leaves the commit key UNSET and HEAD untouched.
      refute Process.get(:workspace_context_commit)
      assert {:ok, ^before} = Git.rev_parse(fixture.worktree)
    end

    test "a non-git directory is ONE logged warning plus :ok (never a raise)",
         %{tmp_dir: _tmp} do
      # A directory outside the project checkout: `@moduletag :tmp_dir` lives
      # INSIDE this repository, where git would resolve the ENCLOSING repo.
      dir = non_git_dir!("workspace-context")
      context = Path.join(dir, "CONTEXT.md")
      File.write!(context, "# plain directory\n")

      Process.put(:workspace_context_root, dir)
      Process.put(:workspace, workspace_map())

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert WorkspaceDispatch.commit_pending_context() == :ok
        end)

      refute Process.get(:workspace_context_commit)
      refute Process.get(:workspace_vct_branch)
      # Best effort: the file is untouched and the failure is only logged.
      assert File.read!(context) == "# plain directory\n"
      assert log =~ "workspace context commit failed"
    end

    test "an unrelated dirty file is never committed", %{tmp_dir: tmp} do
      fixture = init_vct_worktree!(tmp, "vct-dirty")
      Process.put(:workspace_context_root, fixture.dir)
      Process.put(:workspace, workspace_map())

      File.write!(Path.join(fixture.dir, "CONTEXT.md"), "# Workspace demo\n\nedited\n")
      File.write!(Path.join(fixture.dir, "notes.txt"), "unrelated notes\n")

      assert WorkspaceDispatch.commit_pending_context() == :ok

      commit = Process.get(:workspace_context_commit)
      assert is_binary(commit) and commit != ""

      assert {:ok, names} =
               Git.run(["show", "--name-only", "--pretty=format:", commit], fixture.worktree)

      assert String.split(names, "\n", trim: true) == ["workspaces/demo/CONTEXT.md"]

      # The `CONTEXT.md` step is clean, while `notes.txt` stays uncommitted.
      assert {:ok, ""} = context_status(fixture.dir)
      assert {:ok, status} = Git.run(["status", "--porcelain"], fixture.worktree)
      assert status =~ "notes.txt"
    end

    test "a workspace directory with NO CONTEXT.md is a git-free no-op", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "no-context")
      File.mkdir_p!(dir)
      Process.put(:workspace_context_root, dir)
      Process.put(:workspace, workspace_map())

      assert WorkspaceDispatch.commit_pending_context() == :ok

      # Nothing to commit AND nothing to report: no branch, no commit.
      refute Process.get(:workspace_context_commit)
      refute Process.get(:workspace_vct_branch)
    end

    test "Dispatch.commit_pending_in_worktree/0 also commits the workspace context",
         %{tmp_dir: tmp} do
      member = init_dirty_repo!(tmp, "alpha")
      fixture = init_vct_worktree!(tmp, "vct-dispatch")

      Process.put(:member_worktrees, %{"alpha" => member})
      Process.put(:workspace, workspace_map())
      Process.put(:workspace_context_root, fixture.dir)
      File.write!(Path.join(fixture.dir, "CONTEXT.md"), "# Workspace demo\n\nedited\n")

      assert Dispatch.commit_pending_in_worktree() == :ok

      # BOTH workspace facts are recorded: the member commit and the context one.
      member_commits = Process.get(:workspace_member_commits)
      assert is_binary(member_commits["alpha"]) and member_commits["alpha"] != ""
      assert {:ok, ""} = Git.status(member)

      assert Process.get(:workspace_vct_branch) == @vct_branch
      context_commit = Process.get(:workspace_context_commit)
      assert is_binary(context_commit) and context_commit != ""
      assert {:ok, ^context_commit} = Git.rev_parse(fixture.worktree)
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

  # A real VCT-root repository that ALREADY commits the workspace's own
  # `workspaces/<slug>/CONTEXT.md`, plus a REAL linked worktree of it on the
  # agent's branch — the one repository `commit_pending_context/0` touches.
  defp init_vct_worktree!(tmp, name, slug \\ "demo") do
    repo = init_clean_repo!(tmp, name)
    context_rel = Path.join(["workspaces", slug, "CONTEXT.md"])
    context_path = Path.join(repo, context_rel)
    File.mkdir_p!(Path.dirname(context_path))
    File.write!(context_path, "# Workspace #{slug}\n")
    {:ok, _} = Git.add(repo, context_rel)
    {:ok, _} = Git.commit(repo, "workspace context")
    {:ok, base_sha} = Git.rev_parse(repo)

    worktree = Path.join(tmp, "#{name}-worktree")
    {:ok, _} = Git.add_worktree(repo, worktree, base_sha, @vct_branch)

    %{
      repo: repo,
      worktree: worktree,
      dir: Path.join(worktree, Path.join(["workspaces", slug])),
      base_sha: base_sha
    }
  end

  # The NARROWED status the context step reads: only `CONTEXT.md`, run in the
  # workspace directory itself.
  defp context_status(dir), do: Git.run(["status", "--porcelain", "--", "CONTEXT.md"], dir)

  # A directory that is genuinely NOT a git repository. A `@moduletag :tmp_dir`
  # path would sit INSIDE this project's checkout, so git would resolve the
  # ENCLOSING repository's HEAD from any child directory.
  defp non_git_dir!(label) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "evogit-workspace-dispatch-#{label}-#{:os.getpid()}-" <>
          "#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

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
