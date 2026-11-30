defmodule EvoGit.Agent.Session.VirtualNodeSetupTest do
  @moduledoc """
  The agent-side SETUP contract of a VCT virtual node (`docs/vct-links.md` §6):
  a workspace point runs READ-ONLY in its PHYSICAL directory with NO worktree,
  NO branch and NO commit, so `EvoGit.Agent.Session.Setup` must install a
  repo-less-like process context instead of provisioning a worktree.

  Pinned here:
    * `request_worktree/2` with a virtual ctx puts `:repo_path` = the physical
      directory, `:genesis_repo_root` = the VCT root (framework artifacts never
      land inside a node), `:virtual_node`/`:vct_point`, and touches NO
      `WorktreeManager` (the synthetic worktree path is never created and no
      `.genesis/` dir appears under the node);
    * `bind_worktree/2` is TOTAL for it — it neither raises nor needs a running
      worktree, exactly like the repo-less branch;
    * `build_initial_state/3` threads the four State keys
      (`virtual_node`, `vct_point`, `linked_roots`, `linked_missing`) and takes
      `repo_path` from the ctx `:repo_root` (the physical dir), never the
      synthetic worktree path;
    * `install_process_context/3` re-installs the virtual markers from a
      `%State{}`, so a fresh exchange worker / subagent keeps the tool layer's
      read-only gate.

  `async: true`: every test owns a private temp dir and only reads/cleans its
  OWN process dictionary — no BEAM-global state is written.
  """
  use ExUnit.Case, async: true
  alias EvoGit.Agent.Session.Setup
  alias EvoGit.Agent.State
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode

  @point "vct:///workspaces/demo"
  @linked_roots [
    %EvoGit.Core.LinkedRoot{
      id: "primary",
      root: "/tmp/primary",
      point: "vct:///projects/primary",
      writable: false,
      kind: :project
    }
  ]

  describe "request_worktree/2 for a virtual node" do
    test "installs the physical-dir process context and provisions no worktree" do
      physical = physical_dir!("install")
      synthetic_worktree = Path.join([vct_root(), ".genesis", "workers", "worker_T1_A1"])
      ctx = region_ctx(physical, synthetic_worktree)

      assert :ok = Setup.install_identity(ctx)
      assert :ok = Setup.request_worktree(ctx, self())

      assert Process.get(:repo_path) == physical
      assert Process.get(:virtual_node) == true
      assert Process.get(:vct_point) == @point
      assert Process.get(:genesis_repo_root) == vct_root()
      refute Process.get(:repo_less) == true

      # Nothing was created: neither the synthetic worktree path nor a
      # `.genesis/` directory under the node (which may be a symlinked member
      # of a linked project).
      refute File.exists?(synthetic_worktree)
      refute File.exists?(Path.join(physical, ".genesis"))

      cleanup_process_context()
    end

    test "bind_worktree/2 is total — no raise without a worktree or WorktreeManager" do
      physical = physical_dir!("bind")
      ctx = region_ctx(physical, nil)
      # A non-existent worktree parent would make an ordinary create fail.
      ctx = Keyword.put(ctx, :worktree_path, Path.join(vct_root(), "never/created/here"))

      assert :ok = Setup.bind_worktree(ctx, self())
      assert Process.get(:repo_path) == physical
      assert Process.get(:virtual_node) == true
      assert Process.get(:vct_point) == @point

      cleanup_process_context()
    end
  end

  describe "build_initial_state/3 for a virtual node" do
    test "threads the virtual keys and uses the PHYSICAL dir as repo_path" do
      physical = physical_dir!("state")
      ctx = state_ctx(physical)

      assert {:ok, %State{} = state} =
               Setup.build_initial_state(EvoGit.Agents.Investigator, "inspect", ctx)

      assert state.virtual_node == true
      assert state.vct_point == @point
      assert state.linked_roots == @linked_roots
      assert state.linked_missing == ["vct:///projects/gone"]
      assert state.repo_path == physical
      assert state.worktree == physical
      refute state.repo_less == true
    end

    test "an ordinary ctx keeps every new field at its inert default" do
      physical = physical_dir!("ordinary")

      ordinary_spec = %AgentSpec{
        context_node: %ContextNode{path: "./", repo: physical},
        phylo_node: nil,
        agent_module: EvoGit.Agents.Investigator,
        objective: "inspect",
        opts: []
      }

      ctx =
        Keyword.merge(state_ctx(physical),
          virtual_node: false,
          vct_point: nil,
          spec: ordinary_spec
        )

      assert {:ok, %State{} = state} =
               Setup.build_initial_state(EvoGit.Agents.Investigator, "inspect", ctx)

      refute state.virtual_node
      assert state.vct_point == nil
      assert state.linked_roots == []
      assert state.linked_missing == []
    end
  end

  describe "install_process_context/3 from a %State{}" do
    test "a re-installed context keeps the virtual markers" do
      physical = physical_dir!("reinstall")

      state = %State{
        agent_id: "virtual-reinstall-#{System.unique_integer([:positive])}",
        agent_module: EvoGit.Agents.Investigator,
        depth: 0,
        node_path: "./",
        repo_path: physical,
        repo_root: physical,
        context: ReqLLM.Context.new([]),
        repo_id: "primary",
        task_id: "virtual-task-#{System.unique_integer([:positive])}",
        virtual_node: true,
        vct_point: @point
      }

      assert :ok = Setup.install_process_context(state, nil, self())
      assert Process.get(:repo_path) == physical
      assert Process.get(:virtual_node) == true
      assert Process.get(:vct_point) == @point
      assert Process.get(:genesis_repo_root) == vct_root()

      cleanup_process_context()
    end
  end

  # --- Fixtures ---
  defp physical_dir!(label) do
    unique = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "evogit_virtual_node_#{label}_#{unique}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  # The framework root a virtual node must never collide with: the VCT root
  # (`EvoGit.VCT.root_dir/0` is TOTAL), asserted through the same accessor the
  # implementation uses.
  defp vct_root, do: EvoGit.VCT.root_dir()

  defp spec(physical) do
    %AgentSpec{
      context_node: %ContextNode{path: "./", repo: physical},
      phylo_node: nil,
      agent_module: EvoGit.Agents.Investigator,
      objective: "inspect the workspace",
      repo_id: "primary",
      virtual_node: true,
      opts: [
        virtual_node: true,
        vct_point: @point,
        linked_roots: @linked_roots,
        linked_missing: ["vct:///projects/gone"]
      ]
    }
  end

  defp region_ctx(physical, worktree_path) do
    unique = System.unique_integer([:positive])

    [
      agent_id: "virtual-setup-#{unique}",
      depth: 0,
      repo_root: physical,
      repo_id: "primary",
      worktree_path: worktree_path,
      retries: 0,
      virtual_node: true,
      vct_point: @point,
      spec: spec(physical),
      meta: %SchedMeta{id: unique, depth: 0, spec: spec(physical)}
    ]
  end

  # The exact ctx key set `EvoGit.Agent.Session.build_state/2` supplies.
  defp state_ctx(physical) do
    unique = System.unique_integer([:positive])

    [
      agent_id: "virtual-state-#{unique}",
      depth: 0,
      context_node: %ContextNode{path: "./", repo: physical},
      repo_path: physical,
      current_commit: nil,
      repo_root: physical,
      repo_id: "primary",
      repo_less: false,
      virtual_node: true,
      vct_point: @point,
      task_id: "virtual-task-#{unique}",
      parent_id: nil,
      archive: false,
      persistent_state: true,
      restore_agent_state: false,
      foreign_repos: [],
      repo_notes: nil,
      max_turns: 8,
      max_depth: 2,
      max_retries: 3,
      compression_count: 0,
      llm_context_window: 128_000,
      llm_model: "test:model",
      llm_generation_params: [],
      model_spec: nil,
      provider_profile_id: nil,
      model_id: nil,
      model_id_locked: false,
      prompt_cache_key: nil,
      session_mode: :oneshot,
      quality_level: nil,
      custom_agent_id: nil,
      attachments: nil,
      spec: spec(physical)
    ]
  end

  # `on_exit` runs in another process, so hygiene happens in the TEST process.
  defp cleanup_process_context do
    for key <- [
          :repo_path,
          :genesis_repo_root,
          :virtual_node,
          :vct_point,
          :repo_less,
          :evogit_agent_id,
          :evogit_agent_depth,
          :evogit_started_at,
          :evogit_repo_id
        ] do
      Process.delete(key)
    end

    :ok
  end
end
