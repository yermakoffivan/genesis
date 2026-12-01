defmodule EvoGit.AgentScheduler.SubagentsTest do
  @moduledoc """
  Pins the `EvoGit.AgentScheduler.Subagents` contracts: the spatial contract
  gates, workspace member delegation, `store_sub_result/3,4` result storage and
  the parent resume paths.

  ## Why `async: false`

  One forcing GLOBAL: the app-env seam `:worktree_create_fun`, read at create
  admission by the app-global `EvoGit.AgentScheduler.WorktreeManager`. Every
  `spawn_validated_subagents/5` case that ACCEPTS a spec now dispatches a REAL
  `EvoGit.Agent.Session`, and each session's `:internal, :start` event asks
  WorktreeManager for a worktree (`EvoGit.Agent.Session.Setup.bind_worktree/2`).
  The module installs a refusing create safety net and the gating describe
  overrides it with a PARKED probe, so no create pipeline, worktree copy or LLM
  call ever runs here — and a concurrently running module would observe that
  seam. Every ETS row is written under this module's fixed ids (9000-9002,
  9100-9101) and deleted in `on_exit`; no test wipes a table or asserts on its
  size.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.State
  alias EvoGit.AgentScheduler.Subagents
  alias EvoGit.Agent.Result
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode

  # Safety net for the WHOLE module: unless a describe installs its own probe,
  # ANY accidental session start fails the create immediately (the session
  # raises on that error and dies) instead of copying a worktree into a fixture
  # repo or reaching a real LLM call.
  setup do
    old_create = Application.get_env(:evo_git, :worktree_create_fun)
    Application.put_env(:evo_git, :worktree_create_fun, &refusing_create/5)
    on_exit(fn -> restore_app_env(:worktree_create_fun, old_create) end)
    :ok
  end

  # Dummy agent modules for testing agent_type dispatch

  defmodule DummyReadOnlyAgent do
    def agent_type, do: :read
    def delegation_level, do: :high
    def run(_objective, _ctx), do: :ok
  end

  defmodule DummyReadWriteAgent do
    def agent_type, do: :read_write
    def delegation_level, do: :high
    def run(_objective, _ctx), do: :ok
  end

  # --- Helpers ---

  defp parent_state(path: path, repo: repo, repo_id: repo_id) do
    %{
      context_node: %ContextNode{path: path, repo: repo},
      repo_id: repo_id
    }
  end

  # The parent's LIVE SPEC for a workspace run holding `member_ids` — the ONE
  # authority `Subagents.parent_workspace/1` reads. `AgentSpec.new/5` fills BOTH
  # channels a real workspace root spec carries: the promoted `workspace` field
  # and the `:workspace` opt.
  defp workspace_parent(member_ids) do
    AgentSpec.new(
      %ContextNode{path: "./", repo: "/ws", repo_id: "primary"},
      %PhyloGraphNode{repo: "/ws", base_commit: "abc", current_commit: "abc"},
      DummyReadWriteAgent,
      "workspace parent",
      workspace: workspace_facts(member_ids)
    )
  end

  # The REAL summary row the scheduler stores for that parent: a
  # `%EvoGit.AgentScheduler.AgentState{}`, which has NO `:workspace` field at all
  # (`Agent.Session.Summary.apply_updates/2` drops keys it does not know). Reading
  # the parent's authority from HERE is the defect this module pins.
  defp workspace_parent_state(repo) do
    %AgentState{
      context_node: %ContextNode{path: "./", repo: repo, repo_id: "primary"},
      llm_model: "test:model",
      max_retries: 3,
      max_depth: 8,
      repo_id: "primary"
    }
  end

  # The workspace facts a child spawned at `node_path` inherits: the SAME
  # computation `SubagentProcessing` runs (`WorkspaceScope.reach/2` then
  # `WorkspaceScope.restrict/2`), so the child's member list is the real one.
  defp child_workspace(member_ids, node_path) do
    workspace = workspace_facts(member_ids)
    {reached, relative_path} = EvoGit.Agent.WorkspaceScope.reach(workspace, node_path)
    {EvoGit.Agent.WorkspaceScope.restrict(workspace, reached), relative_path}
  end

  # The string-keyed workspace facts a live agent carries.
  defp workspace_facts(member_ids) do
    %{
      "point" => "vct:///workspaces/demo",
      "slug" => "demo",
      "name" => "demo",
      "description" => nil,
      "path" => "/ws",
      "members" =>
        member_ids
        |> Enum.with_index()
        |> Enum.map(fn {id, index} ->
          %{
            "id" => id,
            "role" => if(index == 0, do: "primary", else: "member"),
            "name" => id,
            "path" => "/ws/#{id}",
            "point" => "vct:///projects/#{id}"
          }
        end)
    }
  end

  # A WORKSPACE child spec: its workspace facts ride the `:workspace` opt (the
  # channel `SubagentProcessing` builds them on).
  defp workspace_spec(workspace, opts \\ []) do
    repo = Keyword.get(opts, :repo, "/ws")
    path = Keyword.get(opts, :path, "./")

    %AgentSpec{
      context_node: %ContextNode{path: path, repo: repo},
      phylo_node: %PhyloGraphNode{repo: repo, base_commit: "abc123", current_commit: "abc123"},
      agent_module: DummyReadWriteAgent,
      objective: "workspace child objective",
      repo_id: "primary",
      opts: [workspace: workspace]
    }
  end

  defp spec(path: path, repo: repo, repo_id: repo_id, agent_module: agent_module) do
    %AgentSpec{
      context_node: %ContextNode{path: path, repo: repo},
      phylo_node: %PhyloGraphNode{repo: repo, base_commit: "abc123", current_commit: "abc123"},
      agent_module: agent_module,
      objective: "test objective",
      repo_id: repo_id
    }
  end

  # A real git repo with one commit. The spawn path runs
  # `validate_subagent_not_ignored` → `Git.check_ignore(repo, ...)` on every
  # spec, spawning the `git` executable with `cd: <repo path>` — a missing
  # fixture directory makes the ERTS port program print
  # `spawn: Could not cd to <path>` straight to stderr (invisible to
  # ExUnit.CaptureLog), so fixture repos used through `spawn_validated_subagents/5`
  # must exist on disk.
  defp fixture_repo(root) do
    File.mkdir_p!(root)
    {:ok, _} = Git.init(root)
    File.write!(Path.join(root, "README.md"), "# fixture repo\n")
    {:ok, _} = Git.add(root, "README.md")
    {:ok, _} = Git.commit(root, "initial commit")
    root
  end

  # --- Session seams (see `@moduledoc`) ---

  # The module-level default: refuse every create, so an accidental session
  # start dies immediately (the session raises on the create error) instead of
  # running real worktree I/O.
  defp refusing_create(_agent_id, _repo_root, _worktree_path, _spec, _meta) do
    {:error, {:worktree_create_failed, "no create expected in this test"}}
  end

  defp ensure_ets_table(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [:set, :public, :named_table])
    end
  end

  defp base_sched_meta(parent_id, sub_indices) do
    %SchedMeta{
      id: parent_id,
      depth: 0,
      spec: %AgentSpec{
        context_node: %ContextNode{path: "./", repo: "/test"},
        phylo_node: %PhyloGraphNode{repo: "/test", base_commit: "abc", current_commit: "abc"},
        agent_module: nil,
        objective: "test",
        repo_id: "primary"
      },
      sub_agent_indices: sub_indices,
      sub_agent_results: %{}
    }
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:evo_git, key)
  defp restore_app_env(key, value), do: Application.put_env(:evo_git, key, value)

  # --- Cross-repo delegation ---

  # --- Cross-repo facts ---
  # A child spec's repo id is a FACT (worktree/merge routing), never an admission
  # rule: the retired foreign-repo gate is gone, so a differing repo id is
  # admitted exactly like a same-repo one.
  describe "validate_spatial_contract_for_spec/3 — no cross-repo gate" do
    test "admits a read-only child whose repo id differs from the parent's" do
      parent = parent_state(path: "./", repo: "/home/user/primary", repo_id: "primary")

      spec =
        spec(
          path: "./src",
          repo: "/home/user/original",
          repo_id: "original",
          agent_module: DummyReadOnlyAgent
        )

      assert Subagents.validate_spatial_contract_for_spec(1, parent, spec) == :ok
    end

    test "admits a read-write child whose repo id differs from the parent's" do
      parent = parent_state(path: "./", repo: "/home/user/primary", repo_id: "primary")

      spec =
        spec(
          path: "./src",
          repo: "/home/user/original",
          repo_id: "original",
          agent_module: DummyReadWriteAgent
        )

      assert Subagents.validate_spatial_contract_for_spec(1, parent, spec) == :ok
    end
  end

  # --- Same-repo delegation ---

  # --- Workspace member delegation ---
  describe "validate_workspace_member_scope/2 — workspace member delegation" do
    # END-TO-END shape: the parent's authority is its LIVE SPEC (what the
    # scheduler holds in `%SchedMeta{}.spec`), NEVER its `%AgentState{}` summary
    # row — that struct has no `:workspace` field at all, which is exactly why
    # every workspace child used to be refused.
    test "a workspace spawn is admitted from the parent's live SPEC, never its summary row" do
      parent_state = workspace_parent_state("/ws")
      refute Map.has_key?(parent_state, :workspace)
      parent = workspace_parent(["alpha", "beta"])
      assert %EvoGit.Core.Workspace{} = parent.workspace
      assert is_map(Keyword.fetch!(parent.opts, :workspace))
      parent_meta = %SchedMeta{base_sched_meta(9001, %{}) | spec: parent}

      for {node_path, expected_members, relative_path} <- [
            {"./alpha/src", ["alpha"], "./src"},
            {"./", ["alpha", "beta"], "./"}
          ] do
        {child_facts, child_relative_path} = child_workspace(["alpha", "beta"], node_path)
        # The child's own workspace is NARROWED to the member(s) it reaches.
        assert EvoGit.Agent.WorkspaceScope.member_ids(child_facts) == expected_members
        assert child_relative_path == relative_path
        spec = workspace_spec(child_facts, path: relative_path, repo: "/ws")

        assert Subagents.validate_workspace_member_scope(
                 Subagents.parent_workspace(parent_meta),
                 spec
               ) ==
                 :ok

        assert Subagents.validate_spatial_contract_for_spec(9001, parent_state, spec, parent_meta) ==
                 :ok
      end

      # A member the parent does NOT hold is a cross-boundary write: refused.
      out_of_scope =
        workspace_spec(workspace_facts(["gamma"]), path: "./gamma/src", repo: "/ws/gamma")

      assert {:error, {:workspace_member_out_of_scope, msg}} =
               Subagents.validate_spatial_contract_for_spec(
                 9001,
                 parent_state,
                 out_of_scope,
                 parent_meta
               )

      assert msg =~ "it names member(s) 'gamma'"
      assert msg =~ "Your workspace holds: 'alpha', 'beta'."
    end

    test "accepts a child scoped to ONE member the parent holds" do
      parent = workspace_parent(["alpha", "beta"])
      {child_facts, relative_path} = child_workspace(["alpha", "beta"], "./alpha/src")
      spec = workspace_spec(child_facts, path: relative_path, repo: "/ws/alpha")
      assert EvoGit.Agent.WorkspaceScope.member_ids(child_facts) == ["alpha"]
      assert Subagents.validate_workspace_member_scope(parent, spec) == :ok

      assert Subagents.validate_workspace_member_scope(Subagents.parent_workspace(parent), spec) ==
               :ok
    end

    test "accepts a child scoped to EVERY member the parent holds" do
      parent = workspace_parent(["alpha", "beta"])
      {child_facts, relative_path} = child_workspace(["alpha", "beta"], "./")
      spec = workspace_spec(child_facts, path: relative_path)
      assert EvoGit.Agent.WorkspaceScope.member_ids(child_facts) == ["alpha", "beta"]

      assert Subagents.validate_workspace_member_scope(Subagents.parent_workspace(parent), spec) ==
               :ok

      # A child narrowing to the non-primary member alone is equally in scope.
      narrower = workspace_spec(workspace_facts(["beta"]))
      assert Subagents.validate_workspace_member_scope(parent, narrower) == :ok
    end

    test "refuses a child naming a member outside the parent's scope" do
      parent = workspace_parent(["alpha", "beta"])
      spec = workspace_spec(workspace_facts(["alpha", "gamma"]), path: "./gamma/src")

      assert {:error, {:workspace_member_out_of_scope, msg}} =
               Subagents.validate_workspace_member_scope(parent, spec)

      assert msg =~ "may only be scoped to the members its parent already holds"
      assert msg =~ "it names member(s) 'gamma'"
      assert msg =~ "Your workspace holds: 'alpha', 'beta'."
      assert msg =~ "report the needed change back to the user or parent agent"
    end

    test "refuses a child whose workspace names no member at all" do
      parent = workspace_parent(["alpha"])
      spec = workspace_spec(%{"point" => "vct:///workspaces/demo", "members" => []})

      assert {:error, {:workspace_member_out_of_scope, msg}} =
               Subagents.validate_workspace_member_scope(parent, spec)

      assert msg =~ "its workspace names no member at all"
      assert msg =~ "Your workspace holds: 'alpha'."
    end

    test "refuses any member when the parent is not running in a workspace" do
      # A genuine NON-workspace parent: its spec carries no workspace facts, so a
      # workspace child is refused rather than silently admitted.
      parent =
        AgentSpec.new(
          %ContextNode{path: "./", repo: "/home/user/primary", repo_id: "primary"},
          %PhyloGraphNode{repo: "/home/user/primary", base_commit: "abc", current_commit: "abc"},
          DummyReadWriteAgent,
          "ordinary parent"
        )

      parent_meta = %SchedMeta{base_sched_meta(9002, %{}) | spec: parent}
      spec = workspace_spec(workspace_facts(["alpha"]))

      assert {:error, {:workspace_member_out_of_scope, msg}} =
               Subagents.validate_workspace_member_scope(parent, spec)

      assert msg =~ "You are not running in a workspace."

      assert {:error, {:workspace_member_out_of_scope, ^msg}} =
               Subagents.validate_spatial_contract_for_spec(
                 9002,
                 workspace_parent_state("/home/user/primary"),
                 spec,
                 parent_meta
               )

      # An ordinary non-workspace child is untouched by the workspace rule.
      ordinary =
        spec(
          path: "./src",
          repo: "/home/user/primary",
          repo_id: "primary",
          agent_module: DummyReadWriteAgent
        )

      assert Subagents.validate_spatial_contract_for_spec(
               9002,
               workspace_parent_state("/home/user/primary"),
               ordinary,
               parent_meta
             ) == :ok
    end

    test "a workspace child is admitted without any cross-repo rule (member scope wins)" do
      # The child's repo id differs from the parent's AND it is a `:read_write`
      # module — the two conditions that would refuse an ordinary cross-repo
      # spawn — yet an in-scope workspace child is accepted.
      parent = workspace_parent(["alpha", "beta"])
      parent_meta = %SchedMeta{base_sched_meta(9003, %{}) | spec: parent}
      parent_state = workspace_parent_state("/ws")
      {child_facts, relative_path} = child_workspace(["alpha", "beta"], "./beta/src")
      spec = workspace_spec(child_facts, path: relative_path, repo: "/ws/beta")

      assert Subagents.validate_spatial_contract_for_spec(9003, parent_state, spec, parent_meta) ==
               :ok

      out_of_scope =
        workspace_spec(workspace_facts(["gamma"]), path: "./gamma/src", repo: "/ws/gamma")

      assert {:error, {:workspace_member_out_of_scope, _msg}} =
               Subagents.validate_spatial_contract_for_spec(
                 9003,
                 parent_state,
                 out_of_scope,
                 parent_meta
               )
    end

    test "refuses an out-of-scope workspace child through spawn_validated_subagents/5", %{
      tmp_dir: tmp_dir
    } do
      member_repo = fixture_repo(Path.join(tmp_dir, "workspace_members"))
      ensure_ets_table(:evogit_sched_meta)
      ensure_ets_table(:evogit_agent_summary)
      parent = workspace_parent(["alpha"])
      parent_meta = %SchedMeta{base_sched_meta(9000, %{}) | depth: 0, spec: parent}
      :ets.insert(:evogit_sched_meta, {9000, parent_meta})
      :ets.insert(:evogit_agent_summary, {9000, workspace_parent_state(member_repo)})

      on_exit(fn ->
        for id <- [9000, 9100] do
          :ets.delete(:evogit_sched_meta, id)
          :ets.delete(:evogit_agent_summary, id)
        end
      end)

      # The child names `gamma`, which its parent's workspace does not hold: the
      # batch is refused BEFORE any session is dispatched (no worktree create,
      # no LLM call — the module's refusing net never even fires).
      spec = workspace_spec(workspace_facts(["gamma"]), path: "./gamma/src", repo: member_repo)
      state = %State{next_agent_id: 9100}
      ref = make_ref()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:noreply, _} =
                   Subagents.spawn_validated_subagents(
                     9000,
                     parent_meta,
                     [spec],
                     {self(), ref},
                     state
                   )
        end)

      assert log =~ "workspace_member_out_of_scope"
      assert_receive {^ref, [{:error, {:workspace_member_out_of_scope, msg}}]}
      assert msg =~ "it names member(s) 'gamma'"
      assert msg =~ "Your workspace holds: 'alpha'."
      # Nothing was registered for the refused child.
      assert :ets.lookup(:evogit_agent_summary, 9100) == []
    end
  end

  describe "validate_spatial_contract_for_spec/3 — same-repo delegation" do
    test "allows read-write child at descendant path" do
      parent = parent_state(path: "./", repo: "/home/user/primary", repo_id: "primary")

      spec =
        spec(
          path: "./src",
          repo: "/home/user/primary",
          repo_id: "primary",
          agent_module: DummyReadWriteAgent
        )

      assert Subagents.validate_spatial_contract_for_spec(1, parent, spec) == :ok
    end

    test "rejects read-write child at sibling path" do
      parent = parent_state(path: "./src", repo: "/home/user/primary", repo_id: "primary")

      spec =
        spec(
          path: "./lib",
          repo: "/home/user/primary",
          repo_id: "primary",
          agent_module: DummyReadWriteAgent
        )

      assert {:error, {:spatial_contract_violation, msg}} =
               Subagents.validate_spatial_contract_for_spec(1, parent, spec)

      assert msg =~ "read-write"
    end

    test "allows read-only child at any path regardless of parent" do
      parent = parent_state(path: "./src", repo: "/home/user/primary", repo_id: "primary")

      spec =
        spec(
          path: "./lib",
          repo: "/home/user/primary",
          repo_id: "primary",
          agent_module: DummyReadOnlyAgent
        )

      assert Subagents.validate_spatial_contract_for_spec(1, parent, spec) == :ok
    end
  end

  # --- Error paths: recycled parent entries ---
  #
  # These fire when ETS entries are missing — e.g. the parent was recycled by
  # `cancel_agent` while a subagent completes in flight. Uses distinctive
  # ids (9000+) so they never collide with the entries of sibling describes.

  describe "error paths — recycled parent entries" do
    setup do
      ensure_ets_table(:evogit_sched_meta)
      ensure_ets_table(:evogit_agent_summary)

      on_exit(fn ->
        :ets.delete(:evogit_sched_meta, 9000)
        :ets.delete(:evogit_sched_meta, 9001)
        :ets.delete(:evogit_sched_meta, 9002)
        :ets.delete(:evogit_agent_summary, 9000)
      end)

      :ok
    end

    test "store_sub_result/3 drops the result when the parent entry is missing" do
      parent_id = 9000
      sub_id = 9001

      # A pre-existing unrelated entry must survive untouched
      existing = base_sched_meta(9002, %{})
      :ets.insert(:evogit_sched_meta, {9002, existing})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok =
                   Subagents.store_sub_result(
                     parent_id,
                     sub_id,
                     {:ok, %Result{result: "done", commit_sha: "abc"}}
                   )
        end)

      assert log =~ "recycled"
      # No entry was created for the recycled parent — the result was dropped
      assert :ets.lookup(:evogit_sched_meta, parent_id) == []
      # Pre-existing entries are untouched
      assert :ets.lookup_element(:evogit_sched_meta, 9002, 2) == existing
    end

    test "maybe_resume_parent/2 leaves the state unchanged when the parent entry is missing" do
      state = %State{}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ^state = Subagents.maybe_resume_parent(state, 9000)
        end)

      assert log =~ "recycled"
    end

    test "spawn_validated_subagents/5 replies with errors when the parent agent_state is missing" do
      parent_id = 9000
      sub_id = 9001

      parent = base_sched_meta(parent_id, %{})
      :ets.insert(:evogit_sched_meta, {parent_id, parent})

      specs = [
        %AgentSpec{
          context_node: %ContextNode{path: "./", repo: "/test"},
          phylo_node: %PhyloGraphNode{repo: "/test", base_commit: "abc", current_commit: "abc"},
          agent_module: DummyReadOnlyAgent,
          objective: "test"
        }
      ]

      state = %State{}
      ref = make_ref()
      from = {self(), ref}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:noreply, ^state} =
                   Subagents.spawn_validated_subagents(parent_id, parent, specs, from, state)
        end)

      assert log =~ "recycled"
      # The blocked caller gets an error reply for every spec
      assert_receive {^ref, [{:error, :parent_recycled}]}
      # Nothing was spawned or registered for any subagent id
      assert :ets.lookup(:evogit_sched_meta, sub_id) == []
      # The parent entry itself is untouched
      assert :ets.lookup_element(:evogit_sched_meta, parent_id, 2) == parent
    end

    test "dispatch_ready_parent/3 resumes with ordered results when the agent_state is missing" do
      parent_id = 9000
      ref = make_ref()

      meta = %{
        base_sched_meta(parent_id, %{})
        | worktree: "/tmp/wt",
          sub_agent_from: {self(), ref},
          total_sub_specs: 1,
          sub_agent_results: %{0 => {:ok, %Result{result: "done", commit_sha: "abc"}}}
      }

      :ets.insert(:evogit_sched_meta, {parent_id, meta})
      state = %State{}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ^state = Subagents.dispatch_ready_parent(state, parent_id, meta)
        end)

      # Agent state missing → commit_sha falls back to "unknown"
      assert log =~ "state missing on resume"
      assert log =~ "commit unknown"

      # The blocked caller still receives the ordered results
      assert_receive {^ref, [{:ok, %Result{result: "done"}}]}

      # The sched_meta entry is reset for the resumed run
      updated = :ets.lookup_element(:evogit_sched_meta, parent_id, 2)
      assert updated.status == :running
      assert updated.sub_agent_from == nil
      assert updated.sub_agent_results == %{}
      assert updated.pending_sub_agents == MapSet.new()
      assert updated.sub_agent_indices == %{}
      assert updated.total_sub_specs == 0
    end

    test "dispatch_ready_parent/3 resumes with a repo-less parent state (current_commit nil)" do
      parent_id = 9000
      ref = make_ref()

      meta = %{
        base_sched_meta(parent_id, %{})
        | worktree: "/tmp/wt",
          sub_agent_from: {self(), ref},
          total_sub_specs: 1,
          sub_agent_results: %{0 => {:ok, %Result{result: "done", commit_sha: "abc"}}}
      }

      :ets.insert(:evogit_sched_meta, {parent_id, meta})

      # The PRODUCTION row shape with no temporal identity: the merged
      # `dispatch_ready_parent/3` has a `%AgentState{current_commit: nil}` arm
      # (repo-less parents), so the commit used for its log is "unknown".
      :ets.insert(:evogit_agent_summary, {
        parent_id,
        %AgentState{
          parent_id: nil,
          current_commit: nil,
          mode: :oneshot,
          context_node: %ContextNode{path: "./", repo: "/test", repo_id: "primary"},
          llm_model: nil,
          max_retries: 15,
          max_depth: 8
        }
      })

      state = %State{}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ^state = Subagents.dispatch_ready_parent(state, parent_id, meta)
        end)

      # The row WAS found and the repo-less arm handled the nil temporal
      # identity: no "state missing" warning, and no struct-field crash (the
      # defect this case pins). The "commit unknown" label itself is an
      # `info` line, filtered out by the suite's `:warning` log level.
      refute log =~ "state missing on resume"
      refute log =~ "KeyError"

      # The blocked caller still receives the ordered results.
      assert_receive {^ref, [{:ok, %Result{result: "done"}}]}

      # The sched_meta entry is reset for the resumed run, exactly as on the
      # missing-state path.
      updated = :ets.lookup_element(:evogit_sched_meta, parent_id, 2)
      assert updated.status == :running
      assert updated.sub_agent_from == nil
      assert updated.sub_agent_results == %{}
      assert updated.pending_sub_agents == MapSet.new()
      assert updated.sub_agent_indices == %{}
      assert updated.total_sub_specs == 0
    end
  end
end
