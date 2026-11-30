defmodule EvoGit.Agent.Session.WorkspaceSetupTest do
  @moduledoc """
  The agent-side SETUP contract of a WRITABLE WORKSPACE run
  (`docs/workspace-model.md` §3): the root agent sits one directory ABOVE its
  member repositories, in a private VIEW directory of member symlinks, with ONE
  ordinary git worktree per member on ONE shared branch name.

  Pinned here:
    * `EvoGit.AgentScheduler.WorkspaceDispatch.put_facts/4` — the task-scoped
      path of EVERY member plus the view directory land on the `%SchedMeta{}`,
      and `worktree` names the PRIMARY member's worktree (the value every
      single-repo consumer reads);
    * `Setup.request_worktree/2` provisions exactly that: the member worktrees
      exist in each member repository, the VIEW directory is the agent's
      `:repo_path` (never a member repository), `:genesis_repo_root` is the VCT
      root, and the workspace facts (`:workspace`, `:workspace_view`,
      `:member_worktrees`, `:workspace_primary_worktree`,
      `:workspace_context_root`, `:workspace_point`, `:workspace_members`) are on
      the process dictionary;
    * `Setup.build_initial_state/3` threads those facts onto the `%State{}` with
      the VIEW directory as `repo_path`/`worktree`;
    * `Setup.install_process_context/3` re-installs them from a `%State{}`, so a
      fresh exchange worker keeps them;
    * an ordinary (non-workspace) spec is UNCHANGED: no workspace key is
      installed and `repo_path`/`worktree` stay the single worktree.

  `async: false`: the app-global `WorktreeManager` monitors the owner whose death
  reclaims the member worktrees, and the shared scheduler ETS tables hold the
  registration rows this suite writes. Every agent id is per-test unique and
  every repository is a per-test temp dir.
  """
  use ExUnit.Case, async: false

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Session.Setup
  alias EvoGit.Agent.State
  alias EvoGit.AgentScheduler
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.Store, as: SchedStore
  alias EvoGit.AgentScheduler.WorkspaceDispatch
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Core.Workspace

  @workspace_pdict_keys [
    :workspace,
    :workspace_view,
    :member_worktrees,
    :workspace_primary_worktree,
    :workspace_context_root,
    :workspace_point,
    :workspace_members
  ]

  describe "WorkspaceDispatch.put_facts/4 — the SchedMeta facts" do
    test "records one path per member plus the view, with worktree = the PRIMARY member" do
      {workspace, [first, second]} = workspace!("facts")
      spec = workspace_spec(workspace, first.sha)

      meta = %SchedMeta{
        id: unique_agent_id(),
        depth: 0,
        spec: spec,
        task_id: "task-facts",
        task_number: 7
      }

      {meta, worktree} = WorkspaceDispatch.put_facts(meta, spec, 3, "/unused/primary")

      assert meta.member_worktrees == %{
               "one" => Path.join([first.repo, ".genesis", "workers", "worker_T7_A3"]),
               "two" => Path.join([second.repo, ".genesis", "workers", "worker_T7_A3"])
             }

      assert meta.workspace_view ==
               EvoGit.Runtime.Workspace.View.path("task-facts", 3)

      # `worktree` names the PRIMARY member's worktree — the value every
      # single-repo consumer reads — and is what the dispatch records.
      assert meta.worktree == worktree
      assert worktree == meta.member_worktrees["one"]
    end

    test "an ordinary spec gets its meta and worktree back unchanged" do
      spec = %AgentSpec{
        context_node: %ContextNode{path: "./", repo: "/tmp/ordinary"},
        phylo_node: nil,
        agent_module: EvoGit.Agents.Investigator,
        objective: "inspect",
        opts: []
      }

      meta = %SchedMeta{id: unique_agent_id(), depth: 0, spec: spec, task_number: 7}

      assert WorkspaceDispatch.put_facts(meta, spec, 3, "/tmp/ordinary/worktree") ==
               {meta, "/tmp/ordinary/worktree"}

      assert meta.member_worktrees == %{}
      assert meta.workspace_view == nil
    end
  end

  describe "Setup.request_worktree/2 for a workspace" do
    test "provisions one member worktree each and installs the VIEW directory context" do
      {workspace, [first, second]} = workspace!("install")
      File.write!(Path.join(workspace.path, "CONTEXT.md"), "# Workspace\n")

      {spec, meta} = register_agent!(workspace, task_number: 7, task_local_id: 3)
      {meta, _worktree} = WorkspaceDispatch.put_facts(meta, spec, 3, "/unused")
      SchedStore.put_sched_meta(meta.id, meta)

      parent = self()
      owner = spawn_workspace_setup(parent, ctx(workspace, spec, meta), @workspace_pdict_keys)

      assert_receive {:workspace_setup, ^owner, :ok, facts}, 30_000

      # The cwd is the VIEW directory, never a member repository; the framework
      # root is the VCT root so nothing is written inside a member.
      assert facts.repo_path == meta.workspace_view
      assert facts.workspace_view == meta.workspace_view
      assert facts.genesis_repo_root == EvoGit.VCT.root_dir()
      refute facts.repo_less == true

      # The workspace facts, STRING-keyed, plus the sandbox's member roster.
      assert facts.workspace == Workspace.to_map(workspace)
      assert facts.workspace_point == workspace.point
      assert facts.workspace_context_root == workspace.path
      assert Map.keys(facts.member_worktrees) |> Enum.sort() == ["one", "two"]
      assert facts.workspace_primary_worktree == meta.member_worktrees["one"]

      assert Enum.sort(Enum.map(facts.workspace_members, & &1.id)) == ["one", "two"]

      # ONE worktree per member inside that member's OWN repository, plus the
      # view's member symlinks pointing at them.
      assert File.dir?(meta.member_worktrees["one"])
      assert File.dir?(meta.member_worktrees["two"])

      assert File.read_link!(Path.join(meta.workspace_view, "one")) ==
               meta.member_worktrees["one"]

      assert File.read_link!(Path.join(meta.workspace_view, "two")) ==
               meta.member_worktrees["two"]

      # The member repositories' own working trees were never written: only the
      # framework's own `.genesis/` directory is untracked in them.
      for repo <- [first.repo, second.repo] do
        assert {:ok, status} = Git.status(repo)

        assert Enum.all?(
                 String.split(status, "\n", trim: true),
                 &String.starts_with?(&1, "?? .genesis/")
               )
      end

      finish_owner(owner, meta.id)
    end
  end

  describe "Setup.build_initial_state/3 for a workspace" do
    test "threads the workspace facts and uses the VIEW directory as repo_path" do
      {workspace, [first, _second]} = workspace!("state")
      view_dir = EvoGit.Runtime.Workspace.View.path("task-state", 4)
      File.mkdir_p!(view_dir)
      File.mkdir_p!(Path.join(view_dir, "one"))
      File.mkdir_p!(Path.join(view_dir, "two"))
      on_exit(fn -> File.rm_rf!(view_dir) end)

      member_worktrees = %{
        "one" => "/never/one/worktree",
        "two" => "/never/two/worktree"
      }

      spec = workspace_spec(workspace, first.sha)

      ctx =
        state_ctx(workspace, spec,
          repo_path: view_dir,
          workspace_view: view_dir,
          member_worktrees: member_worktrees
        )

      assert {:ok, %State{} = state} =
               Setup.build_initial_state(EvoGit.Agents.Investigator, "inspect", ctx)

      assert state.repo_path == view_dir
      assert state.worktree == view_dir
      assert state.workspace == Workspace.to_map(workspace)
      assert state.workspace_view == view_dir
      assert state.member_worktrees == member_worktrees
      assert state.vct_point == workspace.point
      refute state.repo_less == true

      # An explicit node path INSIDE a member resolves through that member's
      # symlink, so a child scoped to one member still starts.
      member_ctx =
        state_ctx(workspace, spec, repo_path: view_dir)
        |> Keyword.put(:context_node, %ContextNode{path: "./one", repo: view_dir})

      assert {:ok, %State{} = member_state} =
               Setup.build_initial_state(EvoGit.Agents.Investigator, "inspect", member_ctx)

      assert member_state.node_path == "./one"
    end

    test "an ordinary ctx keeps every workspace field at its inert default" do
      repo = tmp_dir!("ordinary")

      ordinary_spec = %AgentSpec{
        context_node: %ContextNode{path: "./", repo: repo},
        phylo_node: %PhyloGraphNode{repo: repo, base_commit: nil, current_commit: nil},
        agent_module: EvoGit.Agents.Investigator,
        objective: "inspect",
        opts: []
      }

      ctx =
        state_ctx(nil, ordinary_spec, repo_path: Path.join(repo, ".genesis/workers/worker_T1_A1"))

      File.mkdir_p!(ctx[:repo_path])

      assert {:ok, %State{} = state} =
               Setup.build_initial_state(EvoGit.Agents.Investigator, "inspect", ctx)

      # Byte-identical to the pre-workspace state: no workspace keys, and
      # repo_path/worktree are the ordinary single worktree.
      assert state.workspace == nil
      assert state.workspace_view == nil
      assert state.member_worktrees == %{}
      assert state.repo_path == ctx[:repo_path]
      assert state.worktree == ctx[:repo_path]
    end
  end

  describe "Setup.install_process_context/3 from a %State{}" do
    test "a re-installed context keeps the workspace facts" do
      {workspace, [_first, _second]} = workspace!("reinstall")
      view_dir = EvoGit.Runtime.Workspace.View.path("task-reinstall", 5)
      File.mkdir_p!(view_dir)
      on_exit(fn -> File.rm_rf!(view_dir) end)

      member_worktrees = %{"one" => "/never/one/worktree", "two" => "/never/two/worktree"}

      state = %State{
        agent_id: unique_agent_id(),
        agent_module: EvoGit.Agents.Investigator,
        depth: 0,
        node_path: "./",
        repo_path: view_dir,
        repo_root: view_dir,
        context: ReqLLM.Context.new([]),
        repo_id: "primary",
        task_id: "task-reinstall-#{System.unique_integer([:positive])}",
        workspace: Workspace.to_map(workspace),
        workspace_view: view_dir,
        member_worktrees: member_worktrees
      }

      assert :ok = Setup.install_process_context(state, nil, self())

      assert Process.get(:repo_path) == view_dir
      assert Process.get(:workspace) == Workspace.to_map(workspace)
      assert Process.get(:workspace_view) == view_dir
      assert Process.get(:member_worktrees) == member_worktrees
      assert Process.get(:workspace_primary_worktree) == "/never/one/worktree"
      assert Process.get(:workspace_context_root) == workspace.path
      assert Process.get(:workspace_point) == workspace.point
      assert Enum.sort(Enum.map(Process.get(:workspace_members), & &1.id)) == ["one", "two"]
      assert Process.get(:genesis_repo_root) == EvoGit.VCT.root_dir()
      refute Process.get(:repo_less) == true

      cleanup_process_context()
    end

    test "an ordinary %State{} installs NONE of the workspace keys" do
      repo = tmp_dir!("reinstall-ordinary")
      worktree = Path.join(repo, ".genesis/workers/worker_T1_A1")
      File.mkdir_p!(worktree)

      state = %State{
        agent_id: unique_agent_id(),
        agent_module: EvoGit.Agents.Investigator,
        depth: 0,
        node_path: "./",
        repo_path: worktree,
        repo_root: repo,
        context: ReqLLM.Context.new([]),
        repo_id: "primary",
        task_id: "task-ordinary-#{System.unique_integer([:positive])}"
      }

      assert :ok = Setup.install_process_context(state, nil, self())

      assert Process.get(:repo_path) == worktree
      assert Process.get(:genesis_repo_root) == repo

      for key <- @workspace_pdict_keys do
        refute key in Process.get_keys(), "unexpected workspace key #{inspect(key)}"
      end

      cleanup_process_context()
    end
  end

  # --- Fixtures -------------------------------------------------------------

  defp tmp_dir!(label) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "evogit_ws_setup_#{label}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp unique_agent_id, do: 8_910_000 + System.unique_integer([:positive])

  defp init_repo!(label) do
    repo = tmp_dir!(label)
    assert {:ok, _} = Git.init(repo)
    File.write!(Path.join(repo, "README.md"), "# #{label}\n")
    assert {:ok, _} = Git.add(repo, "README.md")
    assert {:ok, _} = Git.commit(repo, "initial")
    assert {:ok, sha} = Git.rev_parse(repo)
    %{repo: repo, sha: sha}
  end

  # Two real member repositories plus the workspace over them, with its own
  # physical directory (holding the workspace CONTEXT.md when a test writes one).
  defp workspace!(label) do
    first = init_repo!("#{label}-one")
    second = init_repo!("#{label}-two")

    workspace = %Workspace{
      point: "vct:///workspaces/#{label}",
      slug: label,
      name: String.capitalize(label),
      path: tmp_dir!("#{label}-ws"),
      members: [
        %Workspace.Member{id: "one", role: "primary", name: "one", path: first.repo},
        %Workspace.Member{id: "two", role: "member", name: "two", path: second.repo}
      ]
    }

    {workspace, [first, second]}
  end

  defp workspace_spec(workspace, sha) do
    %AgentSpec{
      context_node: %ContextNode{path: "./", repo: workspace.path},
      phylo_node: %PhyloGraphNode{
        repo: workspace.path,
        base_commit: sha,
        current_commit: sha
      },
      agent_module: EvoGit.Agents.Investigator,
      objective: "inspect the workspace",
      repo_id: "primary",
      workspace: workspace,
      opts: [workspace: Workspace.to_map(workspace), persistent_state: false]
    }
  end

  # Writes both scheduler ETS rows so the member-worktree pipeline can derive
  # the ONE shared branch name.
  defp register_agent!(workspace, opts) do
    agent_id = unique_agent_id()
    spec = workspace_spec(workspace, hd(workspace.members).path |> repo_sha!())

    meta = %SchedMeta{
      id: agent_id,
      depth: 0,
      spec: spec,
      task_id: "task-ws-setup-#{System.unique_integer([:positive])}",
      task_number: Keyword.fetch!(opts, :task_number)
    }

    agent_state = %AgentScheduler.AgentState{
      context_node: %ContextNode{path: "./", repo: workspace.path},
      llm_model: "test:model",
      max_retries: 3,
      max_depth: 8,
      repo_root: workspace.path,
      task_local_id: Keyword.fetch!(opts, :task_local_id)
    }

    SchedStore.put_agent_state(agent_id, agent_state)
    SchedStore.put_sched_meta(agent_id, meta)

    {spec, meta}
  end

  defp repo_sha!(path) do
    assert {:ok, sha} = Git.rev_parse(path)
    sha
  end

  # The exact ctx key set the dispatch supplies for a workspace run.
  defp ctx(workspace, spec, meta) do
    [
      agent_id: meta.id,
      depth: 0,
      repo_root: workspace.path,
      repo_id: "primary",
      worktree_path: meta.worktree,
      retries: 0,
      workspace: Workspace.to_map(workspace),
      workspace_view: meta.workspace_view,
      member_worktrees: meta.member_worktrees,
      spec: spec,
      meta: meta
    ]
  end

  # Runs `Setup.request_worktree/2` in a SPAWNED owner process (the pids the
  # `WorktreeManager` monitors), reports the resulting process dictionary and
  # then PARKS, so this test can drain the manager's reclaim deterministically
  # before its repos are removed.
  defp spawn_workspace_setup(parent, ctx, keys) do
    spawn(fn ->
      result =
        with :ok <- Setup.install_identity(ctx) do
          Setup.request_worktree(ctx, self())
        end

      facts =
        Map.new(keys ++ [:repo_path, :genesis_repo_root, :repo_less], &{&1, Process.get(&1)})

      send(parent, {:workspace_setup, self(), result, facts})

      receive do
        :exit_please -> Process.exit(self(), :kill)
      end
    end)
  end

  # Kills the owner and waits until the manager has fully processed the :DOWN
  # (its registrations for the agent are gone and the member worktrees are
  # removed) — an EVENT-DRIVEN barrier, never a fixed sleep.
  defp finish_owner(owner, agent_id) do
    ref = Process.monitor(owner)
    send(owner, :exit_please)
    assert_receive {:DOWN, ^ref, :process, ^owner, _reason}, 10_000

    wait_until(fn ->
      not Map.has_key?(:sys.get_state(EvoGit.AgentScheduler.WorktreeManager).agents, agent_id)
    end)
  end

  defp wait_until(fun, timeout \\ 30_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(15)
        do_wait_until(fun, deadline)

      true ->
        flunk("wait_until timed out")
    end
  end

  # The exact ctx key set `EvoGit.Agent.Session.build_state/2` supplies.
  defp state_ctx(workspace, spec, opts) do
    repo_path = Keyword.fetch!(opts, :repo_path)
    unique = System.unique_integer([:positive])

    base = [
      agent_id: unique_agent_id(),
      depth: 0,
      context_node: %ContextNode{path: "./", repo: repo_path},
      repo_path: repo_path,
      current_commit: nil,
      repo_root: repo_path,
      repo_id: "primary",
      repo_less: false,
      task_id: "workspace-state-#{unique}",
      parent_id: nil,
      archive: false,
      persistent_state: false,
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
      spec: spec
    ]

    base =
      case workspace do
        nil ->
          base

        %Workspace{} = workspace ->
          base ++
            [
              workspace: Workspace.to_map(workspace),
              workspace_view: Keyword.get(opts, :workspace_view),
              member_worktrees: Keyword.get(opts, :member_worktrees) || %{},
              vct_point: workspace.point
            ]
      end

    Keyword.merge(base, Keyword.drop(opts, [:repo_path]))
  end

  # `on_exit` runs in another process, so hygiene happens in the TEST process.
  defp cleanup_process_context do
    for key <- @workspace_pdict_keys ++ [:repo_path, :genesis_repo_root, :repo_less] do
      Process.delete(key)
    end

    :ok
  end
end
