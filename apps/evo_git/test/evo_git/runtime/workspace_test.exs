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
    * `complete/3` → `EvoGit.Runtime.Helpers.workspace_report/4`: the
      `repos: %{member_id => %{commit_sha, branch_name, base_sha}}` map for EVERY
      member, the PRIMARY member mirrored onto the top-level
      `commit_sha` / `branch_name`, and the `vct` entry whose `point` is always
      the workspace point while its `commit_sha` / `branch_name` come from the
      root `%Result{}`'s `workspace_commit` / `workspace_branch` fields (the sha
      abbreviated to its first 12 characters, both `nil` when absent);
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
  alias EvoGit.Runtime.Helpers
  alias EvoGit.Runtime.Workspace, as: WorkspaceRuntime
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

  describe "complete/3 — the workspace report" do
    test "repos per member, primary mirror on top, and the vct report entry" do
      {workspace, [first, second]} = real_workspace!("report")

      # The PRIMARY member changed (a real commit on its shared branch), the
      # second member did not.
      branch = "evogit-agent-T7-A3"
      File.write!(Path.join(first.repo, "member-work.txt"), "work\n")
      assert {:ok, _} = Git.add(first.repo, "member-work.txt")
      assert {:ok, _} = Git.commit(first.repo, "member one work")
      assert {:ok, member_sha} = Git.rev_parse(first.repo)

      usage = %Usage{}

      # The workspace-level VCT commit the AGENT made in its own completion
      # path: it rides the ROOT `%Result{}` — no git runs in the report.
      workspace_commit = String.duplicate("c", 40)

      result = %Result{
        result: "done",
        commit_sha: member_sha,
        branch: branch,
        usage: usage,
        agent_count: 2,
        member_commits: %{"one" => member_sha},
        workspace_commit: workspace_commit,
        workspace_branch: "vct-branch"
      }

      bases = %{"one" => first.sha, "two" => second.sha}

      assert {:ok, map} = WorkspaceRuntime.complete(result, bases, workspace: workspace)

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

      # The vct entry reports the workspace point plus the agent's own VCT
      # commit (abbreviated) and branch.
      assert map.vct == %{
               point: workspace.point,
               commit_sha: String.slice(workspace_commit, 0, 12),
               branch_name: "vct-branch"
             }
    end

    test "a workspace whose primary member did not change mirrors its base with a nil branch" do
      {workspace, [first, second]} = real_workspace!("report-untouched")

      result = %Result{result: "no changes", commit_sha: nil}
      bases = %{"one" => first.sha, "two" => second.sha}

      assert {:ok, map} = WorkspaceRuntime.complete(result, bases, workspace: workspace)

      assert map.commit_sha == first.sha
      assert map.branch_name == nil
      # No `workspace_commit`/`workspace_branch` on the result: the vct entry
      # still names the workspace point, with a nil commit and branch.
      assert map.vct == %{point: workspace.point, commit_sha: nil, branch_name: nil}
      assert map.repos["one"] == %{commit_sha: first.sha, branch_name: nil, base_sha: first.sha}
      assert map.repos["two"] == %{commit_sha: second.sha, branch_name: nil, base_sha: second.sha}
    end
  end

  describe "Helpers.workspace_report/4" do
    test "the vct entry abbreviates the result's workspace_commit and carries its branch" do
      {workspace, _members} = workspace_dir!("report-vct")

      sha = String.duplicate("d", 40)

      result = %Result{
        result: "done",
        commit_sha: nil,
        workspace_commit: sha,
        workspace_branch: "b"
      }

      assert {:ok, map} = Helpers.workspace_report(result, workspace, %{})

      assert map.vct == %{
               point: workspace.point,
               commit_sha: String.slice(sha, 0, 12),
               branch_name: "b"
             }
    end

    test "a result without the workspace fields reports a nil commit and branch" do
      {workspace, _members} = workspace_dir!("report-vct-absent")

      result = %Result{result: "done", commit_sha: nil}

      assert {:ok, map} = Helpers.workspace_report(result, workspace, %{})

      assert map.vct == %{point: workspace.point, commit_sha: nil, branch_name: nil}
    end

    test "the vct entry carries exactly point, commit_sha and branch_name" do
      {workspace, _members} = workspace_dir!("report-vct-keys")

      result = %Result{
        result: "done",
        commit_sha: nil,
        workspace_commit: String.duplicate("e", 40),
        workspace_branch: "branch"
      }

      assert {:ok, map} = Helpers.workspace_report(result, workspace, %{})

      assert map.vct |> Map.keys() |> Enum.sort() == [:branch_name, :commit_sha, :point]
    end

    test "an empty or absent workspace_commit/workspace_branch reports nil" do
      {workspace, _members} = workspace_dir!("report-vct-blank")

      # Only a truly absent or EMPTY value normalizes to nil; the report reads
      # the two fields defensively and never invents a commit.
      for blank <- ["", nil] do
        result = %Result{
          result: "done",
          commit_sha: nil,
          workspace_commit: blank,
          workspace_branch: blank
        }

        assert {:ok, map} = Helpers.workspace_report(result, workspace, %{})
        assert map.vct == %{point: workspace.point, commit_sha: nil, branch_name: nil}
      end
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
