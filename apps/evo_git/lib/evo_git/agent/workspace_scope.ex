defmodule EvoGit.Agent.WorkspaceScope do
  @moduledoc """
  PURE workspace delegation scope maths for a VCT WORKSPACE run.

  `docs/workspace-model.md` §3 is authoritative: a workspace agent sits one
  directory above every member repository and owns the members it may touch.

  A workspace agent's `%EvoGit.Agent.State{}` carries its own `workspace` facts
  as a plain STRING-KEYED map — `"point"`, `"slug"`, `"name"`, `"description"`,
  `"path"` and an ordered `"members"` list of `%{"id", "role", "name", "path",
  "point"}` — ALREADY restricted to the members that agent may touch (`nil` for
  an ordinary agent).

  Subagent delegation narrows that scope further, by the node path the child is
  requested at (`EvoGit.Agent.SubagentProcessing.build_subagent_specs/3`):

    * `"./<member-id>"` or `"./<member-id>/…"` — where `<member-id>` IS a member
      id of the parent — reaches exactly that member;
    * `"./"`, or any path not under a member id, reaches EVERY member of the
      parent.

  A single-member workspace therefore behaves the same way either spelling
  does: the one member is the whole scope.

  Nothing here touches the filesystem, a git repository or a process: the
  caller supplies the parent's view directory and its per-member worktrees, and
  gets a scope back.
  """

  alias EvoGit.Platform

  @typedoc "The string-keyed workspace facts one agent carries."
  @type workspace :: %{optional(String.t()) => term()}

  @typedoc "One workspace member (string-keyed: id, role, name, path, point)."
  @type member :: %{optional(String.t()) => term()}

  @doc """
  The workspace facts a state-like map carries, or `nil` for an ordinary agent
  (and for a degenerate workspace with no member at all).
  """
  @spec facts(map()) :: workspace() | nil
  def facts(state) when is_map(state) do
    case Map.get(state, :workspace) do
      %{} = workspace -> if member_ids(workspace) == [], do: nil, else: workspace
      _ -> nil
    end
  end

  def facts(_state), do: nil

  @doc "The workspace's ordered member maps."
  @spec members(workspace()) :: [member()]
  def members(%{} = workspace) do
    case Map.get(workspace, "members") do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  def members(_workspace), do: []

  @doc "The workspace's ordered member ids."
  @spec member_ids(workspace()) :: [String.t()]
  def member_ids(%{} = workspace) do
    workspace
    |> members()
    |> Enum.map(&member_id/1)
    |> Enum.reject(&is_nil/1)
  end

  def member_ids(_workspace), do: []

  @doc """
  A COPY of the workspace map restricted to `ids`, preserving member ORDER and
  each member's stored `"role"` — the primary member keeps `"primary"` even
  when it is the only member left.
  """
  @spec restrict(workspace(), [String.t()]) :: workspace()
  def restrict(%{} = workspace, ids) when is_list(ids) do
    keep = MapSet.new(ids)

    Map.put(
      workspace,
      "members",
      Enum.filter(members(workspace), &MapSet.member?(keep, member_id(&1)))
    )
  end

  @doc """
  Rewrites an ABSOLUTE request that lies inside the parent's own scope to the
  equivalent WORKSPACE-RELATIVE path.

  The scope is, in order: one of the parent's member WORKTREES (this agent's own
  copy, the writable place), one of its members' REAL repository paths (mapped
  onto that member, never written directly), or the parent's view directory (the
  symlink spelling). A RELATIVE request is returned unchanged, and an absolute
  one that lies outside the workspace answers `{:error, :outside_workspace}` so
  the caller can explain the member table instead of guessing.
  """
  @spec request_path(workspace(), String.t() | nil, String.t() | nil, map()) ::
          {:ok, String.t()} | {:error, :outside_workspace}
  def request_path(workspace, raw_path, view_dir, member_worktrees) do
    cond do
      not is_binary(raw_path) -> {:ok, "./"}
      not Platform.absolute_path?(raw_path) -> {:ok, raw_path}
      true -> absolute_request(workspace, raw_path, view_dir, member_worktrees)
    end
  end

  @doc """
  Splits a WORKSPACE-RELATIVE node path into the member ids it REACHES and the
  node path relative to them.

  A path whose first segment is a member id carries that single member; anything
  else reaches every member. The returned path is always `"./"`-rooted.
  """
  @spec reach(workspace(), String.t()) :: {[String.t()], String.t()}
  def reach(%{} = workspace, path) when is_binary(path) do
    ids = member_ids(workspace)

    case segments(path) do
      [first | rest] ->
        if first in ids do
          {[first], join(rest)}
        else
          {ids, join(segments(path))}
        end

      [] ->
        {ids, "./"}
    end
  end

  @doc """
  Resolves the members a child reaches to the base directory and node path its
  CONTEXT NODE is loaded against.

  A child scoped to ONE member is loaded against THAT member's worktree — its
  own repository — at the path relative to it; a child reaching several members
  stays at the parent's view directory with the full workspace-relative path,
  because only the view directory holds one entry per member.
  """
  @spec member_node([String.t()], String.t(), map(), String.t() | nil) ::
          {:ok, String.t() | nil, String.t(), String.t()}
          | {:error, {:missing_member_worktree, String.t()}}
  def member_node([member_id], node_path, member_worktrees, _view_dir) do
    case Map.get(member_worktrees, member_id) do
      path when is_binary(path) and path != "" -> {:ok, member_id, path, node_path}
      _ -> {:error, {:missing_member_worktree, member_id}}
    end
  end

  def member_node(_member_ids, node_path, _member_worktrees, view_dir) do
    {:ok, nil, view_dir, node_path}
  end

  @doc """
  The error fed back to the LLM when an ABSOLUTE request points outside the
  workspace: the requested path plus this agent's own member table and the
  workspace-relative spelling to use instead.
  """
  @spec outside_message(workspace(), String.t() | nil) :: String.t()
  def outside_message(%{} = workspace, raw_path) do
    table =
      workspace
      |> members()
      |> Enum.map(fn member ->
        id = member_id(member) || "?"
        role = Map.get(member, "role") || "member"
        path = Map.get(member, "path") || "unknown"
        "  - #{id} (#{role}): #{path}"
      end)
      |> Enum.join("\n")

    "Absolute path '#{raw_path}' is not inside this workspace. A workspace run is" <>
      " scoped to its member repositories and the path you passed belongs to none of" <>
      " them.\nYour members:\n#{table}\n" <>
      "Use a WORKSPACE-RELATIVE path instead: './<member-id>' or" <>
      " './<member-id>/<path>' to work inside one member, or './' to reach every member."
  end

  @doc "The error for a member the parent's state holds no worktree for."
  @spec missing_worktree_message(String.t()) :: String.t()
  def missing_worktree_message(member_id) do
    "Workspace member '#{member_id}' has no worktree in this agent's run, so a" <>
      " subagent cannot be scoped to it. Report this to the user: the workspace run" <>
      " is missing one of its member worktrees."
  end

  # --- Private ---

  defp member_id(member) when is_map(member), do: Map.get(member, "id")

  defp segments(path) do
    path
    |> Platform.normalize_separators()
    |> Path.split()
    |> Enum.reject(&(&1 in [".", "", "/"]))
  end

  defp join([]), do: "./"
  defp join(segments), do: "./" <> Enum.join(segments, "/")

  defp absolute_request(workspace, abs_path, view_dir, member_worktrees) do
    with :outside <- member_worktree_request(workspace, abs_path, member_worktrees),
         :outside <- member_repo_request(workspace, abs_path) do
      case relative_under(abs_path, view_dir) do
        {:ok, rel} -> {:ok, join(segments(rel))}
        :outside -> {:error, :outside_workspace}
      end
    end
  end

  defp member_worktree_request(workspace, abs_path, member_worktrees) do
    workspace
    |> member_ids()
    |> Enum.find_value(:outside, fn id ->
      case relative_under(abs_path, Map.get(member_worktrees, id)) do
        {:ok, rel} -> {:ok, join([id | segments(rel)])}
        :outside -> nil
      end
    end)
  end

  defp member_repo_request(workspace, abs_path) do
    workspace
    |> members()
    |> Enum.find_value(:outside, fn member ->
      case relative_under(abs_path, Map.get(member, "path")) do
        {:ok, rel} -> {:ok, join([member_id(member) | segments(rel)])}
        :outside -> nil
      end
    end)
  end

  # `rel_path` relative to `base` — `""` when they are the same directory —
  # or `:outside` when it does not lie under `base` at all.
  defp relative_under(_path, base) when not is_binary(base) or base == "", do: :outside

  defp relative_under(path, base) when is_binary(path) do
    base = base |> Platform.normalize_separators() |> Platform.trim_trailing_separators()
    expanded = path |> Platform.safe_expand() |> Platform.normalize_separators()

    if Platform.path_under?(expanded, base) do
      {:ok, expanded |> Path.relative_to(base) |> then(&if(&1 == ".", do: "", else: &1))}
    else
      :outside
    end
  end
end
