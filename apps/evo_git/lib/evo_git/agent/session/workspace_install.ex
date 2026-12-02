defmodule EvoGit.Agent.Session.WorkspaceInstall do
  @moduledoc """
  The WRITABLE WORKSPACE run's install half of `EvoGit.Agent.Session.Setup`.

  A workspace (`EvoGit.Core.Workspace`) is a group of real member repositories,
  and the workspace surface itself lives in the VCT root repository
  (`EvoGit.VCT.root_dir/0`, i.e. `<data_dir>/vct`). A workspace agent therefore
  gets:

    * ONE ordinary git worktree per member repository on the task's ONE shared
      branch (`EvoGit.AgentScheduler.WorkspaceWorktrees.ensure_all/5`), and
    * its OWN worktree of the VCT root repository at
      `<vct_root>/.genesis/workers/worker_T<n>_A<m>`
      (`EvoGit.AgentScheduler.WorkspaceWorktree.ensure/5`), whose
      `<worktree>/workspaces/<slug>` directory is the agent's cwd — one
      DIRECTORY SYMLINK per reached member (named by member `id`, pointing at
      that member's own worktree) plus the workspace's own `CONTEXT.md` as a
      regular file.

  The run's cwd is that `workspaces/<slug>` directory inside a REAL git
  worktree of the VCT root repository; there is no synthetic, non-git
  workspace directory anymore.

  ## Install order

    1. create the member worktrees (`WorkspaceWorktrees.ensure_all/5`);
    2. register them with the `WorktreeManager` as
       `{worktree_path, repo_root, branch}` triples BEFORE any later step can
       raise, marked `keep_on_exit: true` — these worktrees and the shared
       branch on them ARE the deliverable the run's report names;
    3. create the VCT-root worktree (`WorkspaceWorktree.ensure/5`);
    4. register the VCT worktree SEPARATELY with a NIL branch (it is never
       deleted: the run's deliverable is the member commits plus the workspace
       `CONTEXT.md` commits on that branch), so a crash/kill/shutdown reclaims
       the worktree through the manager's abnormal-exit teardown;
    5. install the process-dictionary facts.

  `register_worktrees/4`'s `:keep_on_exit` flag is ENTRY-level (per agent id),
  not per worktree, so once the member registration sets it a later
  `keep_on_exit: false` registration cannot clear it: the VCT worktree
  registration exists to have the path TRACKED, while the NORMAL-end reclaim
  runs in `EvoGit.Agent.Session.terminate/3`.

  Every function here is TOTAL: a failed install raises (so the session's
  crash-retry engages) and answers `:ok` on success.
  """

  require Logger

  alias EvoGit.AgentScheduler.WorkspaceWorktree
  alias EvoGit.AgentScheduler.WorkspaceWorktrees
  alias EvoGit.Core.Workspace

  @doc """
  Provisions the member worktrees and the VCT-root worktree of one workspace
  agent and installs the process-dictionary facts.

  Raises on ANY creation failure, exactly like the single-worktree create path,
  so the session's crash-retry engages instead of running half-provisioned. A
  raised failure AFTER member creation leaves those member worktrees registered
  (and therefore reclaimable through the `WorktreeManager`) because
  registration happens immediately after creation.
  """
  @spec install(keyword() | map(), Workspace.t(), pos_integer(), pid(), keyword()) :: :ok
  def install(ctx, workspace, agent_id, owner_pid, opts \\ []) do
    spec = fetch_field!(ctx, :spec)
    meta = fetch_field!(ctx, :meta)
    planned = get_field(ctx, :member_worktrees) || %{}

    created = create_member_worktrees(workspace, planned, spec, meta, agent_id)

    # Register BEFORE the VCT create, so a failure there leaves the member
    # worktrees registered and reclaimable.
    register_member_worktrees(agent_id, workspace, created, spec, meta, owner_pid)

    facts = create_vct_worktree(workspace, spec, meta, agent_id, created, opts)
    register_vct_worktree(agent_id, facts, owner_pid)

    install_facts(workspace, created, facts, agent_id)
  end

  @doc """
  Derives the `%{worktree: _, vct_root: _}` facts of a workspace run from its
  cwd — the VCT worktree's `workspaces/<slug>` directory — or `nil` when the
  path does not have that shape.

  PURE and TOTAL: a path that is exactly
  `<worktree>/workspaces/<slug>` with `<worktree>` a `worker_*` leaf directly
  under `<vct_root>/.genesis/workers` answers its worktree and VCT root;
  anything else answers `nil`, so a caller installs no `:vct_worktree` /
  `:vct_root` keys.
  """
  @spec vct_facts_from_workspace_dir(term()) ::
          %{worktree: String.t(), vct_root: String.t()} | nil
  def vct_facts_from_workspace_dir(workspace_dir)
      when is_binary(workspace_dir) and workspace_dir != "" do
    worktree = Path.dirname(Path.dirname(workspace_dir))
    workers_root = Path.dirname(worktree)
    genesis_dir = Path.dirname(workers_root)
    vct_root = Path.dirname(genesis_dir)

    if Path.basename(Path.dirname(workspace_dir)) == "workspaces" and
         String.starts_with?(Path.basename(worktree), "worker_") and
         Path.basename(workers_root) == "workers" and
         Path.basename(genesis_dir) == ".genesis" and
         usable_root?(vct_root) do
      %{worktree: worktree, vct_root: vct_root}
    else
      nil
    end
  end

  def vct_facts_from_workspace_dir(_workspace_dir), do: nil

  # A root worth naming: not the filesystem root, not the current dir, and not
  # an escaped `..`.
  defp usable_root?(root) when is_binary(root),
    do: root != "" and root != "/" and root != "." and root != ".."

  defp usable_root?(_root), do: false

  # --- creation ---

  defp create_member_worktrees(workspace, planned, spec, meta, agent_id) do
    case WorkspaceWorktrees.ensure_all(workspace, planned, spec, meta, agent_id) do
      {:ok, created} ->
        created

      {:error, reason} ->
        raise "Failed to create workspace worktrees for agent #{agent_id}: #{inspect(reason)}"
    end
  end

  defp create_vct_worktree(workspace, spec, meta, agent_id, created, opts) do
    ensure_opts = Keyword.put(opts, :member_worktrees, created)

    case WorkspaceWorktree.ensure(workspace, spec, meta, agent_id, ensure_opts) do
      {:ok, facts} ->
        facts

      {:error, reason} ->
        raise "Failed to create the VCT workspace worktree for agent #{agent_id}: " <>
                inspect(reason)
    end
  end

  # --- registration ---

  # Registers EVERY created member worktree with the manager as a
  # `{worktree_path, repo_root, branch_name}` triple. The branch is the task's
  # ONE shared branch (the same one `WorkspaceWorktrees.ensure_all/5` created),
  # resolved from the agent's own durable row; a missing row leaves it `nil`.
  #
  # `keep_on_exit: true`: these worktrees and the shared branch on them ARE the
  # deliverable the run's report names, so a session that ends NORMALLY drops
  # the registration and leaves them standing. An abnormal exit (crash, kill,
  # shutdown) still salvages and reclaims them.
  defp register_member_worktrees(agent_id, workspace, created, spec, meta, owner_pid) do
    branch = workspace_branch(agent_id, meta, spec)

    triples =
      Enum.map(created, fn {member_id, worktree_path} ->
        {worktree_path, workspace_member_path(workspace, member_id), branch}
      end)

    EvoGit.AgentScheduler.WorktreeManager.register_worktrees(
      agent_id,
      triples,
      owner_pid,
      keep_on_exit: true
    )
  end

  # Tracks the VCT-root worktree with a NIL branch, so no teardown ever deletes
  # the branch carrying the workspace `CONTEXT.md` commits. The registration is
  # what lets a crash/kill/shutdown reclaim the worktree directory; a NORMAL
  # session end reclaims it in `EvoGit.Agent.Session.terminate/3`.
  defp register_vct_worktree(agent_id, facts, owner_pid) do
    EvoGit.AgentScheduler.WorktreeManager.register_worktrees(
      agent_id,
      [{facts.worktree, facts.vct_root, nil}],
      owner_pid,
      keep_on_exit: false
    )
  end

  defp workspace_branch(agent_id, meta, spec) do
    case EvoGit.AgentScheduler.Store.get_agent_state(agent_id) do
      {:ok, %{task_local_id: task_local_id}} when is_integer(task_local_id) ->
        EvoGit.AgentScheduler.Worktrees.branch_for(meta, task_local_id, spec)

      _missing_row ->
        nil
    end
  end

  # --- process-dictionary facts ---

  defp install_facts(workspace, created, facts, agent_id) do
    workspace_map = Workspace.to_map(workspace)
    members = workspace_members(workspace, created)

    # The cwd is the VCT worktree's `workspaces/<slug>` directory; `:repo_path`
    # names it (never a member repository) and `:genesis_repo_root` the VCT root,
    # so framework scratch files never land inside a member.
    Process.put(:repo_path, facts.workspace_dir)
    Process.put(:genesis_repo_root, facts.vct_root)
    Process.put(:workspace, workspace_map)
    Process.put(:workspace_dir, facts.workspace_dir)
    Process.put(:workspace_context_root, facts.workspace_dir)
    Process.put(:member_worktrees, created)
    Process.put(:workspace_primary_worktree, primary_member_worktree(workspace_map, created))
    Process.put(:workspace_point, workspace.point)
    Process.put(:workspace_members, members)
    Process.put(:vct_worktree, facts.worktree)
    Process.put(:vct_root, facts.vct_root)

    Logger.info(
      "AgentScheduler: Agent #{agent_id} starting in workspace " <>
        "#{Workspace.describe(workspace)} at #{facts.workspace_dir} " <>
        "(#{map_size(created)} member worktree(s))"
    )

    :ok
  end

  # The `%{id, path, worktree}` list the sandbox consumes: one entry per member
  # this run created a worktree for.
  defp workspace_members(workspace, created) do
    Enum.flat_map(created, fn {member_id, worktree_path} ->
      case workspace_member_path(workspace, member_id) do
        path when is_binary(path) and path != "" ->
          [%{id: member_id, path: path, worktree: worktree_path}]

        _unresolved ->
          []
      end
    end)
  end

  defp workspace_member_path(%Workspace{members: members}, member_id),
    do: Enum.find_value(members, fn member -> if member.id == member_id, do: member.path end)

  defp workspace_member_path(_workspace, _member_id), do: nil

  # The PRIMARY member's worktree (role `"primary"`, else the first member),
  # falling back to the first tracked worktree. TOTAL: an ordinary agent carries
  # no workspace facts, so a nil/absent workspace simply has no primary member.
  # Public because the per-exchange projection (`Setup.process_context/1`) needs
  # it for a hand-built ctx that carries no `workspace_primary_worktree`.
  @doc false
  @spec primary_member_worktree(map() | nil, map()) :: String.t() | nil
  def primary_member_worktree(workspace_map, member_worktrees) do
    Map.get(member_worktrees, primary_member_id(workspace_map)) ||
      member_worktrees |> Map.values() |> Enum.sort() |> List.first()
  end

  defp primary_member_id(workspace_map) when is_map(workspace_map) do
    case Map.get(workspace_map, "members") do
      members when is_list(members) ->
        members = Enum.filter(members, &is_map/1)
        primary = Enum.find(members, &(Map.get(&1, "role") == "primary")) || List.first(members)

        case primary do
          %{"id" => id} when is_binary(id) -> id
          _none -> nil
        end

      _absent ->
        nil
    end
  end

  defp primary_member_id(_workspace_map), do: nil

  # --- plain-data field accessors (keyword list OR map/struct source) ---

  defp fetch_field!(source, key) when is_list(source), do: Keyword.fetch!(source, key)
  defp fetch_field!(source, key), do: Map.fetch!(source, key)

  defp get_field(source, key, default \\ nil)
  defp get_field(source, key, default) when is_list(source), do: Keyword.get(source, key, default)
  defp get_field(source, key, default), do: Map.get(source, key, default)
end
