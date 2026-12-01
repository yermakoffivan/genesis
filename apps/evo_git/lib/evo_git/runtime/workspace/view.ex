defmodule EvoGit.Runtime.Workspace.View do
  @moduledoc """
  The private per-agent WORKSPACE VIEW directory of a workspace run
  (`docs/workspace-model.md` §3).

  A workspace run's root agent sits one directory ABOVE every member
  repository: its cwd is a synthetic view directory that holds

    * one DIRECTORY SYMLINK per required member, named by the member `id`, each
      pointing at THAT agent's own worktree inside that member's repository
      (`<member>/.genesis/workers/worker_T<n>_A<m>`), and
    * the workspace's own `CONTEXT.md` (a symlink to the file in the
      workspace's materialized VCT directory, copied when a symlink is not
      possible).

  The view directory is NOT a git repository: every git command in a workspace
  run is run per member, through its symlink or its worktree path. Nothing here
  ever writes inside a member repository or inside the VCT tree — the view
  directory lives under `<data_dir>/workspace_views/`, outside both.

  Layout: `<data_dir>/workspace_views/<task_id>/<agent_local_id>/`, where the
  data dir resolves as `:data_dir` app env (the test seam) → the configured
  data directory (`EvoGit.Platform.data_dir/0`). The directory belongs to its
  run only: the runtime phase reclaims the task's whole tree (`remove_task/2`)
  at the end of the run — success AND failure — once the report exists.

  Everything is TOTAL: a failure is answered as an error tuple (or, for the
  best-effort parts, logged and ignored) and nothing raises.
  """

  require Logger

  alias EvoGit.Platform

  @doc """
  The view directory of one agent of one task:
  `<data_dir>/workspace_views/<task_id>/<agent_local_id>`.

  ## Options

    - `:data_dir` — test seam overriding the data directory.
  """
  @spec path(String.t() | term(), pos_integer() | String.t() | term(), keyword()) :: String.t()
  def path(task_id, agent_local_id, opts \\ []) do
    Path.join([
      data_dir(opts),
      "workspace_views",
      to_string(task_id),
      to_string(agent_local_id)
    ])
  end

  @doc """
  The TASK-level directory holding every agent's view directory of one task:
  `<data_dir>/workspace_views/<task_id>`.

  Removing it reclaims a whole run in ONE call — the root agent, every
  subagent and any crash-retry leftover.
  """
  @spec task_dir(String.t() | term(), keyword()) :: String.t()
  def task_dir(task_id, opts \\ []) do
    Path.join([data_dir(opts), "workspace_views", to_string(task_id)])
  end

  @doc """
  Materializes the view directory for ONE agent.

  `member_worktrees` is the `member_id => worktree_path` map
  `EvoGit.AgentScheduler.WorkspaceWorktrees.ensure_all/5` answered (a plain
  `{member_id, worktree_path}` enumerable is accepted too). For each pair a
  DIRECTORY SYMLINK `<view_dir>/<member_id>` is created; a stale entry at that
  name is removed first (the symlink itself only — a symlink is never
  followed, so this can never delete a worktree).

  `workspace` supplies the workspace's own `CONTEXT.md`, taken from the
  workspace's materialized directory (`<workspace path>/CONTEXT.md`). That part
  is BEST EFFORT: a workspace with no `CONTEXT.md` yet creates nothing, and a
  failed symlink falls back to a copy.

  Returns `{:ok, view_dir}` or `{:error, term()}` —
  `{:error, {:view_mkdir_failed, reason}}` or
  `{:error, {:view_symlink_failed, member_id, reason}}`.
  """
  @spec create(term(), map() | Enumerable.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def create(workspace, member_worktrees, view_dir) do
    with :ok <- mkdir_p(view_dir),
         :ok <- link_members(member_worktrees, view_dir) do
      link_context(workspace, view_dir)

      {:ok, view_dir}
    end
  end

  @doc """
  Removes a view directory: best effort, TOTAL.

  Only the view directory's own tree is removed. The symlinks inside it are
  removed as links, never followed (see `remove_stale/1`), so no member
  worktree and no VCT file is ever touched.
  """
  @spec remove(String.t() | term()) :: :ok
  def remove(view_dir) when is_binary(view_dir) and view_dir != "" do
    remove_stale(view_dir)

    case File.rm_rf(view_dir) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} ->
        Logger.warning("Runtime.Workspace.View: could not remove #{path}: #{inspect(reason)}")

        :ok
    end
  end

  def remove(_view_dir), do: :ok

  @doc """
  Removes EVERY agent's view directory of one task (the whole
  `<data_dir>/workspace_views/<task_id>` tree): best effort, TOTAL.

  Called at the END of a workspace run — success AND failure — after the report
  and the per-member commits exist, so nothing reads the view again. A task id
  that is not a non-empty binary is a no-op.
  """
  @spec remove_task(String.t() | term(), keyword()) :: :ok
  def remove_task(task_id, opts \\ [])

  def remove_task(task_id, opts) when is_binary(task_id) and task_id != "",
    do: remove(task_dir(task_id, opts))

  def remove_task(_task_id, _opts), do: :ok

  # --- Internals ---

  defp data_dir(opts) do
    Keyword.get(opts, :data_dir) ||
      Application.get_env(:evo_git, :data_dir) ||
      Platform.data_dir()
  end

  defp mkdir_p(view_dir) do
    case File.mkdir_p(view_dir) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Runtime.Workspace.View: could not create #{view_dir}: #{inspect(reason)}")

        {:error, {:view_mkdir_failed, reason}}
    end
  end

  defp link_members(member_worktrees, view_dir) do
    member_worktrees
    |> pairs()
    |> Enum.reduce_while(:ok, fn {member_id, worktree_path}, :ok ->
      case link_member(view_dir, member_id, worktree_path) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp link_member(view_dir, member_id, worktree_path)
       when is_binary(member_id) and is_binary(worktree_path) do
    link_path = Path.join(view_dir, member_id)
    remove_stale(link_path)

    case File.ln_s(worktree_path, link_path) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Runtime.Workspace.View: could not link member #{inspect(member_id)} " <>
            "to #{worktree_path}: #{inspect(reason)}"
        )

        {:error, {:view_symlink_failed, member_id, reason}}
    end
  end

  # A non-binary member id/path cannot name a link — skip it instead of
  # raising inside `Path.join/2`.
  defp link_member(_view_dir, _member_id, _worktree_path), do: :ok

  defp pairs(member_worktrees) when is_map(member_worktrees), do: Map.to_list(member_worktrees)
  defp pairs(member_worktrees) when is_list(member_worktrees), do: member_worktrees
  defp pairs(_member_worktrees), do: []

  # Best effort: a workspace without its own CONTEXT.md creates nothing.
  defp link_context(workspace, view_dir) do
    case context_source(workspace) do
      nil ->
        :ok

      source ->
        link_path = Path.join(view_dir, "CONTEXT.md")
        remove_stale(link_path)

        case File.ln_s(source, link_path) do
          :ok -> :ok
          {:error, _reason} -> copy_context(source, link_path)
        end
    end
  end

  defp context_source(workspace) when is_map(workspace) do
    case field(workspace, :path) do
      path when is_binary(path) and path != "" ->
        context_file = Path.join(path, "CONTEXT.md")
        if File.exists?(context_file), do: context_file

      _no_workspace_path ->
        nil
    end
  end

  defp context_source(_workspace), do: nil

  defp copy_context(source, link_path) do
    case File.cp(source, link_path) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Runtime.Workspace.View: could not expose the workspace CONTEXT.md " <>
            "#{source} in #{Path.dirname(link_path)}: #{inspect(reason)}"
        )

        :ok
    end
  end

  # Removes whatever occupies `path` WITHOUT following a symlink: a symlink is
  # unlinked with `File.rm/1` (its target — a member worktree, a VCT file — is
  # never touched), anything else is removed recursively.
  defp remove_stale(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} -> _ = File.rm(path)
      {:ok, _stat} -> _ = File.rm_rf(path)
      {:error, _reason} -> :ok
    end

    :ok
  end

  # Reads a workspace field under EITHER spelling: a `%EvoGit.Core.Workspace{}`
  # / atom-keyed map, or the STRING-keyed `EvoGit.Core.Workspace.to_map/1`
  # shape a persisted task opt carries.
  defp field(workspace, key) do
    case Map.get(workspace, key) do
      nil -> Map.get(workspace, Atom.to_string(key))
      value -> value
    end
  end
end
