defmodule EvoGit.Runtime.WorkspaceTest do
  @moduledoc """
  The WORKSPACE runtime contract (`docs/workspace-model.md` §3): a
  `vct:///workspaces/<slug>` task is a WRITABLE multi-repository run whose root
  agent works one directory ABOVE its member repositories.

  Pinned here:
    * the spec shape (`phylo_node == nil`, `EvoGit.Agents.Manager` root, the
      workspace's physical directory as the context repo, the STRING-keyed
      `:workspace` map plus `:workspace_point` / `:vct_point`);
    * `EvoGit.AgentScheduler.WorkspaceWorktrees` — ONE ordinary git worktree per
      member inside that member's own repository at
      `<member>/.genesis/workers/<worker>`, on ONE branch name shared by every
      member, based on that member's HEAD, with a failed member undoing exactly
      what the call created;
    * `EvoGit.Runtime.Workspace.View` — one DIRECTORY SYMLINK per member named by
      member `id`, plus the workspace's own `CONTEXT.md`, in a directory that is
      NOT a git repository;
    * `complete/3` → `EvoGit.Runtime.Helpers.workspace_report/4`: the
      `repos: %{member_id => %{commit_sha, branch_name, base_sha}}` map for EVERY
      member, the PRIMARY member mirrored onto the top-level
      `commit_sha` / `branch_name`, and the `vct` context-commit entry;
    * `EvoGit.Runtime.Workspace.ContextCommit` — the best-effort VCT-root commit
      of the workspace's own `CONTEXT.md`;
    * admission (`RuntimeOpts.admit_task_path/1`): a resolvable workspace point
      becomes a non-persistent workspace run, and an unresolvable point OR a
      workspace with no resolved member is refused with
      `{:error, :vct_link_unresolvable}`.

  `async: false`: the `:workspace_run_fun` app-env seam (read by `run/2` at call
  time) is global, and the task-selection cases install it so no LLM is ever
  called. Every agent id is per-test unique, and every directory is a per-test
  temp dir.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Result
  alias EvoGit.Agent.Usage
  alias EvoGit.AgentScheduler.Store, as: SchedStore
  alias EvoGit.AgentScheduler.WorkspaceWorktrees
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Core.Workspace
  alias EvoGit.Runtime.Workspace, as: WorkspaceRuntime
  alias EvoGit.Runtime.Workspace.ContextCommit
  alias EvoGit.Runtime.Workspace.View
  alias EvoGit.TaskRegistry.RuntimeOpts
  alias EvoGit.TaskRegistry.TaskExecutor

  describe "build_spec/2" do
    test "produces the workspace spec shape (nil phylo, Manager root, physical dir)" do
      {workspace, _members} = workspace_dir!("spec")

      spec =
        WorkspaceRuntime.build_spec("do the thing",
          repo_path: workspace.path,
          workspace: workspace,
          task_id: "task-9",
          persistent_state: false
        )

      assert spec.phylo_node == nil
      assert spec.agent_module == EvoGit.Agents.Manager
      assert spec.objective == "do the thing"

      # The workspace facts ride the spec opts, STRING-keyed exactly like a
      # persisted task opt.
      assert spec.opts[:workspace] == Workspace.to_map(workspace)
      assert spec.opts[:workspace]["point"] == workspace.point
      assert spec.opts[:workspace]["members"] |> Enum.map(& &1["id"]) == ["one", "two"]
      assert spec.opts[:workspace_point] == workspace.point
      assert spec.opts[:vct_point] == workspace.point
      assert spec.opts[:task_id] == "task-9"
      assert spec.opts[:persistent_state] == false

      # The physical directory is the context repo; the node path defaults to
      # "./", and the runtime-only locator keys never leak into the spec opts.
      assert %ContextNode{} = spec.context_node
      assert spec.context_node.path == "./"
      assert spec.context_node.repo == workspace.path
      assert spec.context_node.repo_id == "primary"
      refute Keyword.has_key?(spec.opts, :repo_path)
    end

    test "an explicit :node_path is normalised relative to the workspace directory" do
      {workspace, _members} = workspace_dir!("node-path")

      spec =
        WorkspaceRuntime.build_spec("x",
          repo_path: workspace.path,
          workspace: workspace,
          node_path: "sub"
        )

      assert spec.context_node.path == "./sub"
      assert spec.context_node.repo == workspace.path
    end

    test "a spec built without workspace facts carries NO workspace keys" do
      {workspace, _members} = workspace_dir!("no-facts")

      spec = WorkspaceRuntime.build_spec("x", repo_path: workspace.path)

      refute Keyword.has_key?(spec.opts, :workspace)
      refute Keyword.has_key?(spec.opts, :workspace_point)
      refute Keyword.has_key?(spec.opts, :vct_point)
    end

    test "keeps the runtime-only per-member SEED map in the spec opts" do
      {workspace, _members} = workspace_dir!("seed-opts")
      bases = %{"one" => String.duplicate("a", 40)}

      spec =
        WorkspaceRuntime.build_spec("x",
          repo_path: workspace.path,
          workspace: workspace,
          workspace_bases: bases
        )

      # The seed rides the spec opts (canonical atom key, under BOTH caller
      # spellings) so the member worktrees are based on it.
      assert Keyword.get(spec.opts, :workspace_bases) == bases

      string_spec =
        WorkspaceRuntime.build_spec("x", [
          {"workspace_bases", bases},
          repo_path: workspace.path,
          workspace: workspace
        ])

      assert Keyword.get(string_spec.opts, :workspace_bases) == bases
      refute List.keyfind(string_spec.opts, "workspace_bases", 0)

      plain =
        WorkspaceRuntime.build_spec("x",
          repo_path: workspace.path,
          workspace: workspace
        )

      refute Keyword.has_key?(plain.opts, :workspace_bases)
    end

    test "a mode: \"custom\" run builds the Custom root with the resolved agent opts" do
      EvoGit.TestSupport.ConfigDir.isolate!("evogit-workspace-custom")

      {:ok, saved} =
        EvoGit.CustomAgents.save(%{name: "Workspace Reviewer", prompt: "Review the workspace."})

      {workspace, _members} = workspace_dir!("custom")

      spec =
        WorkspaceRuntime.build_spec("x",
          repo_path: workspace.path,
          workspace: workspace,
          mode: "custom",
          agent: saved.id
        )

      assert spec.agent_module == EvoGit.Agents.Custom
      assert Keyword.get(spec.opts, :custom_agent_id) == saved.id
      # The mode itself is a runtime decision, not a spec opt (`RuntimeOpts`
      # admits the STRING spelling and rejects an atom one).
      refute Keyword.has_key?(spec.opts, :mode)
    end

    test "a mode: :custom run accepts the atom spelling" do
      EvoGit.TestSupport.ConfigDir.isolate!("evogit-workspace-custom-atom")

      {:ok, saved} =
        EvoGit.CustomAgents.save(%{name: "Atom Reviewer", prompt: "Review the workspace."})

      {workspace, _members} = workspace_dir!("custom-atom")

      spec =
        WorkspaceRuntime.build_spec("x",
          repo_path: workspace.path,
          workspace: workspace,
          mode: :custom,
          agent: saved.id
        )

      assert spec.agent_module == EvoGit.Agents.Custom
      assert Keyword.get(spec.opts, :custom_agent_id) == saved.id
    end

    test "custom mode without an agent id raises BEFORE any repo I/O" do
      {workspace, _members} = workspace_dir!("custom-missing")

      for mode <- ["custom", :custom] do
        assert_raise ArgumentError, ~r/custom mode requires an agent id/, fn ->
          WorkspaceRuntime.build_spec("x",
            repo_path: workspace.path,
            workspace: workspace,
            mode: mode
          )
        end
      end
    end

    test "a plain evolve spec still defaults to the Manager root" do
      {workspace, _members} = workspace_dir!("plain-root")

      spec =
        WorkspaceRuntime.build_spec("x",
          repo_path: workspace.path,
          workspace: workspace,
          mode: "simple"
        )

      assert spec.agent_module == EvoGit.Agents.Manager
    end
  end

  describe "WorkspaceWorktrees.worker_name/2 + paths/3" do
    test "one ordinary task-scoped path per member, in member order" do
      {workspace, [first, second]} = real_workspace!("paths")

      assert WorkspaceWorktrees.worker_name(%{task_number: 7}, 3) == "worker_T7_A3"

      paths = WorkspaceWorktrees.paths(workspace, %{task_number: 7}, 3)

      assert paths == %{
               "one" => Path.join([first.repo, ".genesis", "workers", "worker_T7_A3"]),
               "two" => Path.join([second.repo, ".genesis", "workers", "worker_T7_A3"])
             }
    end

    test "skips a member with no id or no path, and answers %{} for no members" do
      bare = %Workspace{point: "vct:///workspaces/bare", slug: "bare", name: "Bare"}

      assert WorkspaceWorktrees.paths(bare, %{task_number: 1}, 1) == %{}

      unresolved = %Workspace{
        bare
        | members: [%Workspace.Member{id: "ghost", role: "primary", name: "ghost", path: nil}]
      }

      assert WorkspaceWorktrees.paths(unresolved, %{task_number: 1}, 1) == %{}
    end
  end

  describe "WorkspaceWorktrees.ensure_all/5" do
    test "creates ONE worktree per member, on ONE shared branch, based on that member's HEAD" do
      {workspace, [first, second]} = real_workspace!("ensure")

      {spec, meta} = register_agent!(workspace, task_number: 7, task_local_id: 3)
      paths = WorkspaceWorktrees.paths(workspace, meta, 3)

      assert {:ok, created} = WorkspaceWorktrees.ensure_all(workspace, paths, spec, meta, meta.id)
      assert created == paths

      branch = "evogit-agent-T7-A3"

      for {member_id, worktree_path} <- created do
        member_repo = if member_id == "one", do: first.repo, else: second.repo
        member_sha = if member_id == "one", do: first.sha, else: second.sha

        assert File.dir?(worktree_path)
        assert worktree_path == Path.join([member_repo, ".genesis", "workers", "worker_T7_A3"])

        # The SAME branch name in every member repository, created at that
        # member's OWN HEAD.
        assert {:ok, ^branch} = Git.current_branch(worktree_path)
        assert {:ok, ^member_sha} = Git.rev_parse(worktree_path)
        assert Git.branch_exists?(member_repo, branch)

        # The member's REAL working tree is never written: still at its own
        # HEAD, with nothing but the framework's own `.genesis/` artifact
        # untracked in it.
        assert_untouched_member!(member_repo, member_sha)
      end

      assert :ok = WorkspaceWorktrees.cleanup(created, workspace)

      for {_member_id, worktree_path} <- created do
        refute File.dir?(worktree_path)
      end

      refute Git.branch_exists?(first.repo, branch)
      refute Git.branch_exists?(second.repo, branch)
    end

    test "per-member commits land on the ONE shared branch in each member repository" do
      {workspace, [first, second]} = real_workspace!("commits")

      {spec, meta} = register_agent!(workspace, task_number: 7, task_local_id: 3)
      paths = WorkspaceWorktrees.paths(workspace, meta, 3)

      assert {:ok, created} = WorkspaceWorktrees.ensure_all(workspace, paths, spec, meta, meta.id)

      branch = "evogit-agent-T7-A3"

      for {member_id, worktree_path} <- Map.to_list(created) do
        File.write!(Path.join(worktree_path, "work-#{member_id}.txt"), "#{member_id}\n")
        assert {:ok, _} = Git.add(worktree_path, "work-#{member_id}.txt")
        assert {:ok, _} = Git.commit(worktree_path, "member #{member_id} work")
      end

      committed =
        Map.new(created, fn {member_id, worktree_path} ->
          assert {:ok, branch_name} = Git.current_branch(worktree_path)
          assert branch_name == branch
          {:ok, sha} = Git.rev_parse(worktree_path)
          {member_id, sha}
        end)

      # Every commit is reachable through the SAME branch name in that member's
      # OWN repository, and nowhere else.
      assert {:ok, sha} = Git.rev_parse(first.repo, branch)
      assert sha == committed["one"]
      assert {:ok, sha} = Git.rev_parse(second.repo, branch)
      assert sha == committed["two"]

      # The members' real working trees still show nothing: the work happened in
      # the worktrees only.
      assert_untouched_member!(first.repo, first.sha)
      assert_untouched_member!(second.repo, second.sha)
    end

    test "bases each member worktree on the SEEDED commit when it resolves in THAT repo" do
      {workspace, [first, second]} = real_workspace!("seeded")

      # The previous workspace task's commit in member "one": a real commit
      # reachable from that repository, NOT its current HEAD.
      File.write!(Path.join(first.repo, "previous.txt"), "previous task\n")
      assert {:ok, _} = Git.add(first.repo, "previous.txt")
      assert {:ok, _} = Git.commit(first.repo, "previous task commit")
      assert {:ok, previous} = Git.rev_parse(first.repo)
      refute previous == first.sha

      {spec, meta} = register_agent!(workspace, task_number: 7, task_local_id: 3)

      # "one" is seeded with its OWN previous commit; "two" is seeded with a sha
      # that names a commit only in member "one" (a different repository) and
      # must be ignored there.
      seeded = %{"one" => previous, "two" => previous}
      spec = %{spec | opts: Keyword.put(spec.opts, :workspace_bases, seeded)}
      paths = WorkspaceWorktrees.paths(workspace, meta, 3)

      assert {:ok, created} = WorkspaceWorktrees.ensure_all(workspace, paths, spec, meta, meta.id)

      # The seed RESOLVED for "one": its worktree starts AT that commit.
      assert {:ok, ^previous} = Git.rev_parse(created["one"])

      # The seed did NOT resolve in "two": HEAD fallback, never another
      # repository's history.
      assert {:ok, two_base} = Git.rev_parse(created["two"])
      assert two_base == second.sha

      # The report's base map names exactly the commits the worktrees used.
      assert WorkspaceRuntime.member_bases(workspace, seeded) == %{
               "one" => previous,
               "two" => second.sha
             }

      assert :ok = WorkspaceWorktrees.cleanup(created, workspace)
    end

    test "an unusable seeded base falls back to HEAD with one warning" do
      {workspace, [first, second]} = real_workspace!("seed-bogus")
      bogus = String.duplicate("d", 40)

      {bases, log} =
        with_log(fn ->
          WorkspaceRuntime.member_bases(workspace, %{"one" => "not-a-sha", "two" => bogus})
        end)

      assert bases == %{"one" => first.sha, "two" => second.sha}
      assert log =~ "does not resolve"

      {spec, meta} = register_agent!(workspace, task_number: 7, task_local_id: 3)
      spec = %{spec | opts: Keyword.put(spec.opts, :workspace_bases, %{"one" => bogus})}
      paths = WorkspaceWorktrees.paths(workspace, meta, 3)

      assert {:ok, created} = WorkspaceWorktrees.ensure_all(workspace, paths, spec, meta, meta.id)
      assert {:ok, one_base} = Git.rev_parse(created["one"])
      assert one_base == first.sha
      assert {:ok, two_base} = Git.rev_parse(created["two"])
      assert two_base == second.sha

      assert :ok = WorkspaceWorktrees.cleanup(created, workspace)
    end

    test "a member that is not a git repository fails BEFORE anything is written under it" do
      {workspace, [first, _second]} = real_workspace!("nongit")

      plain = tmp_dir!("nongit-plain")

      broken = %Workspace{
        workspace
        | members: [
            %Workspace.Member{id: "one", role: "primary", name: "one", path: first.repo},
            %Workspace.Member{id: "two", role: "member", name: "two", path: plain}
          ]
      }

      {spec, meta} = register_agent!(broken, task_number: 7, task_local_id: 3)
      paths = WorkspaceWorktrees.paths(broken, meta, 3)

      assert {:error, {:workspace_worktree_failed, "two", {:worktree_create_failed, message}}} =
               WorkspaceWorktrees.ensure_all(broken, paths, spec, meta, meta.id)

      assert message =~ "HEAD unavailable"

      # The failing member was never touched, and the FIRST member's worktree —
      # which this call created before the failure — was undone again (no
      # residue: no directory, no branch).
      refute File.exists?(Path.join(plain, ".genesis"))
      refute File.dir?(paths["one"])
      refute Git.branch_exists?(first.repo, "evogit-agent-T7-A3")
    end

    test "a missing agent-state row answers {:error, {:agent_state_missing, agent_id}}" do
      {workspace, [first, _second]} = real_workspace!("no-row")

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace, first.sha)
      meta = %EvoGit.AgentScheduler.SchedMeta{id: agent_id, depth: 0, spec: spec, task_number: 7}
      paths = WorkspaceWorktrees.paths(workspace, meta, 3)

      assert WorkspaceWorktrees.ensure_all(workspace, paths, spec, meta, agent_id) ==
               {:error, {:agent_state_missing, agent_id}}

      refute File.exists?(Path.join(first.repo, ".genesis"))
    end
  end

  describe "Workspace.View" do
    test "path/3 is <data_dir>/workspace_views/<task_id>/<agent_local_id>" do
      assert View.path("task-1", 2, data_dir: "/data") == "/data/workspace_views/task-1/2"
    end

    test "create/3 links every member by id and exposes the workspace CONTEXT.md" do
      {workspace, [first, second]} = real_workspace!("view")
      File.write!(Path.join(workspace.path, "CONTEXT.md"), "# Workspace context\n")

      view_dir = View.path("task-1", 2, data_dir: tmp_dir!("view-data"))

      member_worktrees = %{
        "one" => Path.join([first.repo, ".genesis", "workers", "worker_T7_A3"]),
        "two" => Path.join([second.repo, ".genesis", "workers", "worker_T7_A3"])
      }

      for {_id, path} <- member_worktrees, do: File.mkdir_p!(path)

      assert {:ok, ^view_dir} = View.create(workspace, member_worktrees, view_dir)

      # ONE DIRECTORY SYMLINK per member, named by member id, pointing at THAT
      # member's worktree.
      for {member_id, worktree_path} <- member_worktrees do
        link = Path.join(view_dir, member_id)
        assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
        assert File.read_link!(link) == worktree_path
        assert File.dir?(link)
      end

      # Plus the workspace's OWN CONTEXT.md, readable THROUGH the view.
      context_link = Path.join(view_dir, "CONTEXT.md")
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(context_link)
      assert File.read_link!(context_link) == Path.join(workspace.path, "CONTEXT.md")
      assert File.read!(context_link) == "# Workspace context\n"

      # The view directory is NOT a git repository: a workspace run's git
      # commands are per member.
      refute File.exists?(Path.join(view_dir, ".git"))
      assert {:error, _} = Git.rev_parse(view_dir)
    end

    test "remove/1 drops the view WITHOUT touching a member worktree" do
      {workspace, [first, _second]} = real_workspace!("view-remove")

      worktree_path = Path.join([first.repo, ".genesis", "workers", "worker_T7_A3"])
      File.mkdir_p!(worktree_path)
      File.write!(Path.join(worktree_path, "keep.txt"), "keep\n")

      view_dir = View.path("task-2", 1, data_dir: tmp_dir!("view-data"))

      assert {:ok, _} = View.create(workspace, %{"one" => worktree_path}, view_dir)
      assert :ok = View.remove(view_dir)

      refute File.dir?(view_dir)
      # The symlink target — the member worktree and its file — survives.
      assert File.dir?(worktree_path)
      assert File.read!(Path.join(worktree_path, "keep.txt")) == "keep\n"
    end

    test "remove_task/2 reclaims EVERY agent's view of one task" do
      data = tmp_dir!("view-task-data")
      task_root = View.task_dir("task-3", data_dir: data)

      assert View.path("task-3", 1, data_dir: data) == Path.join(task_root, "1")
      File.mkdir_p!(View.path("task-3", 1, data_dir: data))
      File.mkdir_p!(View.path("task-3", 2, data_dir: data))

      assert :ok = View.remove_task("task-3", data_dir: data)
      refute File.dir?(task_root)

      # An absent task id is a no-op (a hand-built run, a non-task caller).
      assert :ok = View.remove_task(nil)
      assert :ok = View.remove_task("")
    end
  end

  describe "complete/3 — the workspace report" do
    test "repos per member, primary mirror on top, and the vct context entry" do
      {workspace, [first, second]} = real_workspace!("report")

      # The VCT root the workspace directory lives under: its own `CONTEXT.md`
      # is the ONE auditable artifact a workspace run commits there.
      vct_root = init_vct_root!()
      workspace_dir = Path.join(vct_root, "workspaces/report")
      File.mkdir_p!(workspace_dir)
      File.write!(Path.join(workspace_dir, "CONTEXT.md"), "# Report workspace\n")

      workspace = %{workspace | path: workspace_dir}

      # The PRIMARY member changed (a real commit on its shared branch), the
      # second member did not.
      branch = "evogit-agent-T7-A3"
      File.write!(Path.join(first.repo, "member-work.txt"), "work\n")
      assert {:ok, _} = Git.add(first.repo, "member-work.txt")
      assert {:ok, _} = Git.commit(first.repo, "member one work")
      assert {:ok, member_sha} = Git.rev_parse(first.repo)

      usage = %Usage{}

      result = %Result{
        result: "done",
        commit_sha: member_sha,
        branch: branch,
        usage: usage,
        agent_count: 2,
        member_commits: %{"one" => member_sha}
      }

      bases = %{"one" => first.sha, "two" => second.sha}

      assert {:ok, map} =
               WorkspaceRuntime.complete(result, bases, workspace: workspace, vct_root: vct_root)

      assert map.result == "done"
      assert map.tag == nil
      assert map.usage == usage
      assert map.agent_count == 2

      # ONE entry per member id: the changed member carries its commit + the
      # shared branch, the untouched member keeps its base with a nil branch.
      assert map.repos == %{
               "one" => %{
                 commit_sha: member_sha,
                 branch_name: branch,
                 base_sha: first.sha
               },
               "two" => %{
                 commit_sha: second.sha,
                 branch_name: nil,
                 base_sha: second.sha
               }
             }

      # The top level mirrors the PRIMARY member.
      assert map.commit_sha == member_sha
      assert map.branch_name == branch

      # The workspace's own CONTEXT.md was committed in the VCT root.
      assert %{point: point, commit_sha: short_sha} = map.vct
      assert point == workspace.point
      assert is_binary(short_sha)
      assert byte_size(short_sha) == 12
    end

    test "a workspace whose primary member did not change mirrors its base with a nil branch" do
      {workspace, [first, second]} = real_workspace!("report-untouched")

      result = %Result{result: "no changes", commit_sha: nil}
      bases = %{"one" => first.sha, "two" => second.sha}

      assert {:ok, map} = WorkspaceRuntime.complete(result, bases, workspace: workspace)

      assert map.commit_sha == first.sha
      assert map.branch_name == nil
      # No VCT-root seam: the best-effort context commit answers nil and the
      # report still names the workspace point.
      assert map.vct == %{point: workspace.point, commit_sha: nil}
      assert map.repos["one"] == %{commit_sha: first.sha, branch_name: nil, base_sha: first.sha}
      assert map.repos["two"] == %{commit_sha: second.sha, branch_name: nil, base_sha: second.sha}
    end
  end

  describe "ContextCommit.commit/3 — best-effort VCT context commit" do
    test "commits the workspace's own directory and answers a 12-char sha" do
      root = init_vct_root!()
      point = "vct:///workspaces/foo"
      node_dir = Path.join(root, "workspaces/foo")
      File.mkdir_p!(node_dir)
      File.write!(Path.join(node_dir, "CONTEXT.md"), "# Foo workspace\n")

      short_sha = ContextCommit.commit(point, node_dir, vct_root: root)

      assert is_binary(short_sha)
      assert String.length(short_sha) == 12

      # The commit landed in the VCT root repository and touches ONLY the node.
      assert {:ok, subject} = Git.log(root, ["-1", "--pretty=%s"])
      assert subject == "vct: update context for #{point}"
      assert {:ok, files} = Git.log(root, ["-1", "--name-only", "--pretty=format:"])
      assert files == "workspaces/foo/CONTEXT.md"
    end

    test "an unchanged workspace records a nil sha" do
      root = init_vct_root!()
      point = "vct:///workspaces/foo"
      node_dir = Path.join(root, "workspaces/foo")
      File.mkdir_p!(node_dir)
      File.write!(Path.join(node_dir, "CONTEXT.md"), "# Foo workspace\n")

      assert is_binary(ContextCommit.commit(point, node_dir, vct_root: root))
      # Nothing changed → the no-op commit is normal and records nil.
      assert ContextCommit.commit(point, node_dir, vct_root: root) == nil
    end

    test "a non-git root never fails the task" do
      base = tmp_dir!("no-git-root")
      node_dir = Path.join(base, "workspaces/foo")
      File.mkdir_p!(node_dir)
      File.write!(Path.join(node_dir, "CONTEXT.md"), "# Foo\n")

      assert ContextCommit.commit("vct:///workspaces/foo", node_dir, vct_root: base) == nil
    end

    test "a workspace outside the VCT root is skipped" do
      root = init_vct_root!()
      outside = tmp_dir!("outside")

      assert ContextCommit.commit("vct:///workspaces/foo", outside, vct_root: root) == nil
    end

    test "a non-workspace point is skipped" do
      root = init_vct_root!()
      node_dir = Path.join(root, "projects/foo")
      File.mkdir_p!(node_dir)
      File.write!(Path.join(node_dir, "CONTEXT.md"), "# Foo\n")

      assert ContextCommit.commit("vct:///projects/foo", node_dir, vct_root: root) == nil
    end
  end

  describe "run/1,2" do
    test "answers {:error, :workspace_missing} when the task carries no workspace facts" do
      {workspace, _members} = workspace_dir!("missing")

      assert WorkspaceRuntime.run("x", repo_path: workspace.path) == {:error, :workspace_missing}

      assert WorkspaceRuntime.run(repo_path: workspace.path, objective: "x") ==
               {:error, :workspace_missing}
    end

    test "delegates to the :workspace_run_fun seam with the objective and runtime opts" do
      {workspace, _members} = workspace_dir!("seam")
      facts = Workspace.to_map(workspace)

      with_run_seam(
        fn objective, runtime_opts ->
          send(self(), {:seam, objective, runtime_opts})
          {:ok, %{result: "seam", repos: %{}, vct: %{point: workspace.point, commit_sha: nil}}}
        end,
        fn ->
          assert {:ok, %{result: "seam"}} =
                   WorkspaceRuntime.run("do it",
                     repo_path: workspace.path,
                     workspace: facts,
                     task_id: "task-seam"
                   )

          assert_received {:seam, "do it", runtime_opts}
          assert runtime_opts[:repo_path] == workspace.path
          assert runtime_opts[:workspace] == facts
          assert runtime_opts[:task_id] == "task-seam"

          # run/1 reads the objective from the opts.
          assert {:ok, %{result: "seam"}} =
                   WorkspaceRuntime.run(
                     repo_path: workspace.path,
                     workspace: facts,
                     objective: "x"
                   )

          assert_received {:seam, "x", _opts}
        end
      )
    end

    test "run_fun/0 is nil without the test seam" do
      assert WorkspaceRuntime.run_fun() == nil
    end
  end

  describe "TaskExecutor selection" do
    test "routes an atom-keyed workspace task to Runtime.Workspace.run/2" do
      {workspace, _members} = workspace_dir!("route")
      facts = Workspace.to_map(workspace)

      with_run_seam(
        fn objective, runtime_opts ->
          send(self(), {:seam, objective, runtime_opts})
          {:ok, %{result: "seam", vct: %{point: workspace.point, commit_sha: nil}}}
        end,
        fn ->
          result =
            TaskExecutor.execute_task(
              :evolve,
              [
                path: workspace.path,
                workspace: facts,
                vct_point: workspace.point,
                workspace_point: workspace.point,
                objective: "do it"
              ],
              "route-task"
            )

          assert {:ok, %{result: "seam"}} = result
          assert_received {:seam, "do it", runtime_opts}
          assert runtime_opts[:repo_path] == workspace.path
          assert runtime_opts[:workspace] == facts
          assert runtime_opts[:vct_point] == workspace.point
          # A workspace run is never persistent.
          assert runtime_opts[:persistent_state] == false
        end
      )
    end

    test "routes a STRING-keyed (decoded row) workspace task to Runtime.Workspace.run/2" do
      {workspace, _members} = workspace_dir!("route-string")
      facts = Workspace.to_map(workspace)

      with_run_seam(
        fn objective, runtime_opts ->
          send(self(), {:seam, objective, runtime_opts})
          {:ok, %{result: "seam"}}
        end,
        fn ->
          result =
            TaskExecutor.execute_task(
              :evolve,
              [
                {:path, workspace.path},
                {:objective, "string keyed"},
                {"workspace", facts}
              ],
              "route-task-string"
            )

          assert {:ok, %{result: "seam"}} = result
          assert_received {:seam, "string keyed", runtime_opts}
          assert runtime_opts[:repo_path] == workspace.path
          assert runtime_opts[:workspace] == facts
        end
      )
    end
  end

  describe "RuntimeOpts.admit_task_path/1 on a workspace point" do
    setup do
      tmp = tmp_dir!("admit")
      stack = EvoGit.VCTTest.Helpers.start_stack(tmp)
      %{stack: stack, tmp: tmp}
    end

    test "admits a workspace point as a NON-persistent workspace run", %{tmp: tmp} do
      {point, member} = linked_workspace!(tmp, "admit")

      assert {:ok, opts} = RuntimeOpts.admit_task_path(path: point, persistent_state: true)

      assert opts[:path] == member.workspace_path
      assert opts[:workspace_point] == point
      assert opts[:vct_point] == point
      assert opts[:persistent_state] == false
      assert %{"point" => ^point, "members" => [%{"id" => member_id}]} = opts[:workspace]
      assert is_binary(member_id)
    end

    test "refuses a workspace whose every member is unresolved", %{tmp: tmp} do
      {point, member} = linked_workspace!(tmp, "empty")

      # Forgetting the member's project link leaves the workspace with no
      # RESOLVED member, so there is nowhere to execute.
      assert :ok = EvoGit.VCT.forget(member.point)

      assert RuntimeOpts.admit_task_path(path: point) == {:error, :vct_link_unresolvable}
    end

    test "refuses a point that names nothing" do
      assert RuntimeOpts.admit_task_path(path: "vct:///workspaces/nope") ==
               {:error, :vct_link_unresolvable}

      assert RuntimeOpts.admit_task_path(path: "vct:garbage") ==
               {:error, :vct_link_unresolvable}
    end
  end

  # --- Helpers -------------------------------------------------------------

  defp tmp_dir!(label) do
    dir = Path.join(System.tmp_dir!(), "evogit_ws_#{label}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp unique_agent_id, do: 8_810_000 + System.unique_integer([:positive])

  # Two REAL member repositories plus a workspace over them, carrying the
  # workspace's own physical directory. Returns `{workspace, [first, second]}`.
  defp real_workspace!(label) do
    first = init_repo!("#{label}-one")
    second = init_repo!("#{label}-two")

    workspace = %Workspace{
      point: "vct:///workspaces/#{label}",
      slug: label,
      name: String.capitalize(label),
      description: nil,
      path: tmp_dir!("#{label}-ws"),
      members: [
        %Workspace.Member{id: "one", role: "primary", name: "one", path: first.repo},
        %Workspace.Member{id: "two", role: "member", name: "two", path: second.repo}
      ]
    }

    {workspace, [first, second]}
  end

  # The workspace facts alone (no member directories needed): both members name
  # a path that is never touched.
  defp workspace_dir!(label) do
    workspace = %Workspace{
      point: "vct:///workspaces/#{label}",
      slug: label,
      name: String.capitalize(label),
      path: tmp_dir!("#{label}-ws"),
      members: [
        %Workspace.Member{id: "one", role: "primary", name: "one", path: "/never/one"},
        %Workspace.Member{id: "two", role: "member", name: "two", path: "/never/two"}
      ]
    }

    {workspace, workspace.members}
  end

  defp init_repo!(label) do
    repo = tmp_dir!(label)
    assert {:ok, _} = Git.init(repo)
    File.write!(Path.join(repo, "README.md"), "# #{label}\n")
    assert {:ok, _} = Git.add(repo, "README.md")
    assert {:ok, _} = Git.commit(repo, "initial")
    assert {:ok, sha} = Git.rev_parse(repo)
    %{repo: repo, sha: sha}
  end

  defp init_vct_root! do
    root = tmp_dir!("vct-root")
    assert {:ok, _} = Git.init(root)
    File.write!(Path.join(root, "README.md"), "# VCT root\n")
    assert {:ok, _} = Git.add(root, "README.md")
    assert {:ok, _} = Git.commit(root, "initial")
    root
  end

  defp workspace_spec(workspace, sha) do
    %EvoGit.AgentSpec{
      context_node: %ContextNode{path: "./", repo: workspace.path},
      phylo_node: %PhyloGraphNode{repo: workspace.path, base_commit: sha, current_commit: sha},
      agent_module: EvoGit.Agents.Manager,
      objective: "workspace",
      repo_id: "primary",
      workspace: workspace,
      opts: [workspace: Workspace.to_map(workspace)]
    }
  end

  # Writes BOTH ETS rows so the member worktree pipeline can derive the shared
  # branch name, and answers the spec + meta a real dispatch would build.
  defp register_agent!(workspace, opts) do
    agent_id = unique_agent_id()
    task_number = Keyword.get(opts, :task_number, 7)
    task_local_id = Keyword.get(opts, :task_local_id, 3)
    first = workspace.members |> List.first()

    spec = workspace_spec(workspace, member_base!(first))

    meta = %EvoGit.AgentScheduler.SchedMeta{
      id: agent_id,
      depth: 0,
      spec: spec,
      task_number: task_number
    }

    agent_state = %EvoGit.AgentScheduler.AgentState{
      context_node: %ContextNode{path: "./", repo: workspace.path},
      llm_model: "test:model",
      max_retries: 3,
      max_depth: 8,
      repo_root: workspace.path,
      task_local_id: task_local_id
    }

    SchedStore.put_agent_state(agent_id, agent_state)
    SchedStore.put_sched_meta(agent_id, meta)

    on_exit(fn ->
      SchedStore.delete_sched_meta(agent_id)
      SchedStore.delete_agent_state(agent_id)
    end)

    {spec, meta}
  end

  # A member repository's REAL working tree: its own HEAD, and nothing untracked
  # except the framework's `.genesis/` directory (the worktrees live there).
  defp assert_untouched_member!(repo, sha) do
    assert {:ok, ^sha} = Git.rev_parse(repo)

    assert {:ok, status} = Git.status(repo)

    assert Enum.all?(String.split(status, "\n", trim: true), fn line ->
             String.starts_with?(line, "?? .genesis/")
           end)
  end

  defp member_base!(%Workspace.Member{path: path}) do
    assert {:ok, sha} = Git.rev_parse(path)
    sha
  end

  # A LINKED project member plus a workspace over it, through an isolated VCT
  # stack (`start_stack/2` installs the `:evogit_vct_server` seam here).
  defp linked_workspace!(tmp, label) do
    repo = Path.join(tmp, "repo-#{label}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(repo)
    assert {:ok, _} = Git.init(repo)
    File.write!(Path.join(repo, "README.md"), "# #{label}\n")
    assert {:ok, _} = Git.add(repo, "README.md")
    assert {:ok, _} = Git.commit(repo, "initial")

    assert {:ok, link} = EvoGit.VCT.ensure_link("vct:///projects/#{label}", repo)
    assert {:ok, workspace} = EvoGit.VCT.create_workspace("#{label}-ws", [%{point: link.point}])

    assert {:ok, entry} = EvoGit.VCT.workspace_entries(workspace.point, [])

    member = %{
      point: link.point,
      path: repo,
      workspace_path: entry.path
    }

    {workspace.point, member}
  end

  # Installs the app-env seam for the duration of `fun` (it is read at CALL time
  # by `run/2`, which is why the key is removed again afterwards).
  defp with_run_seam(seam, fun) do
    original = Application.get_env(:evo_git, :workspace_run_fun)
    Application.put_env(:evo_git, :workspace_run_fun, seam)

    try do
      fun.()
    after
      restore_run_seam(original)
    end
  end

  defp restore_run_seam(nil), do: Application.delete_env(:evo_git, :workspace_run_fun)

  defp restore_run_seam(value),
    do: Application.put_env(:evo_git, :workspace_run_fun, value)
end
