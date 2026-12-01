defmodule EvoGit.AgentScheduler.WorkspaceLifecycle do
  @moduledoc """
  Lifecycle facts a WORKSPACE run needs from the scheduler hub.

  A workspace run's repo root is the workspace's PHYSICAL directory
  (`<data_dir>/vct/workspaces/<slug>`), which is not a repository and never has
  a `.genesis/workers/` directory, so scanning it for a task number would always
  answer `1` — every workspace task would reuse `worker_T1_A<m>` /
  `evogit-agent-T1-A<m>` in EVERY member repository and the next run's leftover
  cleanup would destroy the previous run's retained deliverable.

  `next_task_number/2` is the ONE rule that fixes that: a workspace task derives
  its number from its PRIMARY MEMBER repository (the member whose `role` is
  `"primary"`, else the first member with a usable path), so it increments
  exactly like an ordinary task in that repository. Every other spec keeps
  `Dispatch.next_task_number/1` byte-identically.

  Every function here is TOTAL: a missing repo root answers `1` instead of
  raising, and the only I/O is the single `File.ls/1` inside
  `Dispatch.next_task_number/1`.
  """

  alias EvoGit.AgentScheduler.Dispatch
  alias EvoGit.AgentScheduler.WorkspaceDispatch
  alias EvoGit.Core.Workspace

  @doc """
  The task number of a ROOT spawn: a workspace spec's PRIMARY MEMBER repository
  scan, else the ordinary scan of `repo_root`.

  A workspace with no member carrying a usable path (an unresolved/hand-built
  workspace) falls back to `repo_root`, exactly like an ordinary spec, so the
  function never raises and never answers `nil`.
  """
  @spec next_task_number(map(), String.t() | nil) :: pos_integer()
  def next_task_number(spec, repo_root) do
    case primary_member_path(spec) || repo_root do
      root when is_binary(root) and root != "" -> Dispatch.next_task_number(root)
      _absent_root -> 1
    end
  end

  # The PRIMARY member repository of a workspace spec, or `nil` for every other
  # spec.
  defp primary_member_path(spec) do
    case WorkspaceDispatch.spec(spec) do
      %Workspace{} = workspace -> primary_member_repo(workspace)
      _ordinary_spec -> nil
    end
  end

  # The workspace's PRIMARY member repository: the member whose `role` is
  # `"primary"`, else the first member, else the first member that HAS a path
  # (a hand-built workspace can carry a path-less member in a leading slot).
  defp primary_member_repo(workspace) do
    workspace |> Workspace.primary() |> member_path() || first_member_path(workspace)
  end

  defp member_path(%{path: path}) when is_binary(path) and path != "", do: path
  defp member_path(_member), do: nil

  defp first_member_path(%Workspace{members: members}) when is_list(members) do
    Enum.find_value(members, fn
      %{path: path} when is_binary(path) and path != "" -> path
      _member -> nil
    end)
  end

  defp first_member_path(_workspace), do: nil
end
