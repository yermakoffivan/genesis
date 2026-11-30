defmodule EvoGit.Agent.Tools.WorkspaceScope do
  @moduledoc """
  Path scope for a WORKSPACE run — ONE agent working across the member
  repositories of a VCT workspace point.

  Such an agent owns one real git worktree per member repository and is
  WRITABLE, but only inside those worktrees. Its per-agent facts ride the
  process dictionary (installed by `EvoGit.ToolRuntime.Executor`):

    * `:member_worktrees` — `%{member_id => worktree_path}`, THIS agent's scope;
    * `:workspace_context_root` — the workspace's physical directory (inside the
      VCT root repository), the ONE place `write_context`/`edit_context` may
      write.

  Every key is ABSENT for an ordinary (single-repo) agent, so `check_scope/1`
  answers `:not_workspace` and the pre-existing rules run byte-identically.

  The allowed-root maths: a target is allowed when
  `Shared.path_inside_real_root?(target, root)` holds for ANY of the roots — both
  sides are expanded and symlink-resolved through the ONE walker that lives in
  `EvoGit.Agent.Tools.Shared`, and containment is
  `EvoGit.Platform.path_under?/2`. A path that merely sits lexically under a
  worktree but resolves OUTSIDE it (a symlink escape) is therefore refused.
  Nothing here duplicates that walk.
  """

  alias EvoGit.Agent.Tools.Shared

  @doc """
  The write decision for a workspace agent.

  `:not_workspace` when no `:member_worktrees` map is installed (or it is
  empty), `:workspace_allowed` when the target resolves under one of this
  agent's member worktrees, `{:workspace_denied, message}` otherwise — including
  the fail-closed case of a map whose entries carry no usable path.
  """
  @spec check_scope(Path.t()) ::
          :not_workspace | :workspace_allowed | {:workspace_denied, String.t()}
  def check_scope(path) do
    case allowed_roots() do
      nil ->
        :not_workspace

      roots ->
        if Enum.any?(roots, &Shared.path_inside_real_root?(path, &1)) do
          :workspace_allowed
        else
          {:workspace_denied, format_scope_error(path, roots)}
        end
    end
  end

  @doc """
  The CONTEXT.md decision for a workspace agent: the target must resolve under
  `context_root` (the workspace's physical directory). `{:error, message}`
  otherwise, naming that root.
  """
  @spec validate_context_scope(Path.t(), Path.t()) :: :ok | {:error, String.t()}
  def validate_context_scope(path, context_root) do
    if Shared.path_inside_real_root?(path, context_root) do
      :ok
    else
      {:error, format_context_scope_error(path, context_root)}
    end
  end

  @doc """
  The sorted member worktree paths of the calling agent, or `nil` when the
  process is not a workspace agent. An EMPTY list means a workspace agent with
  no usable worktree, which denies every write.
  """
  @spec allowed_roots() :: [Path.t()] | nil
  def allowed_roots do
    case Process.get(:member_worktrees) do
      worktrees when is_map(worktrees) and map_size(worktrees) > 0 ->
        worktrees |> Map.values() |> Enum.filter(&is_binary/1) |> Enum.sort()

      _absent ->
        nil
    end
  end

  @doc """
  Out-of-scope rejection for a WORKSPACE agent: the target is outside every
  member worktree this agent may write to, or escapes one through a symlink.
  """
  @spec format_scope_error(Path.t(), [Path.t()]) :: String.t()
  def format_scope_error(target_path, allowed_roots) do
    roots =
      case allowed_roots do
        [] -> "- (no member worktree is mapped to this agent)"
        paths -> Enum.map_join(paths, "\n", &"- #{&1}")
      end

    """
    Cannot modify '#{target_path}'. This workspace run may only write inside the member repositories mapped to this agent:
    #{roots}
    The path must RESOLVE inside one of them — a path that only looks like a child through a symlink is outside your scope.
    You can still complete work within your assigned members, and remember you don't need to complete the entire task, do what you can and let the user guide the next steps.
    Once finished, report back to the user explaining:
    1. What you have accomplished inside your assigned member repositories
    2. What work remains at '#{target_path}' that requires attention in another member or a higher-level agent
    This allows the user to make an informed decision about how to proceed.
    """
    |> String.trim()
  end

  @doc """
  Out-of-scope rejection for a WORKSPACE agent's CONTEXT.md target: the
  workspace's own context subtree is the ONE context area it may write.
  """
  @spec format_context_scope_error(Path.t(), Path.t()) :: String.t()
  def format_context_scope_error(target_path, context_root) do
    """
    Cannot modify CONTEXT.md at '#{target_path}'. This workspace run may only maintain the workspace's own context under '#{context_root}'.
    A member repository's CONTEXT.md is that repository's own concern — commit it inside the member worktree as a code change, or put the finding in your report.
    """
    |> String.trim()
  end
end
