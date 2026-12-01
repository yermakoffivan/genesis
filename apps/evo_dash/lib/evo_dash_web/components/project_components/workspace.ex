defmodule EvoDashWeb.ProjectComponents.Workspace do
  @moduledoc """
  Pure, TOTAL helpers over ONE flat workspace entry map.

  A project IS a workspace (`docs/workspace-model.md` §1), so every project
  surface reads the FLAT entry map the core returns from
  `EvoGit.VCT.workspace_entries/1,2`:

      %{
        slug: String.t(),
        name: String.t(),
        description: String.t() | nil,
        point: String.t(),
        path: String.t() | nil,
        members: [%{id:, role:, name:, path:, point:}],
        missing: [member_ref],
        nested: [member_ref]
      }

  Every function here is total: a nil, a partially-built map, an unknown
  `role` or a non-list member collection renders instead of raising.
  No function does I/O, none calls gettext and none raises.
  """

  @doc """
  The workspace's canonical point (`vct:///workspaces/<slug>`), or nil.
  """
  def point(entry) when is_map(entry), do: blank_to_nil(Map.get(entry, :point))
  def point(_entry), do: nil

  @doc """
  The immutable slug (the point's last segment), or nil.
  """
  def slug(entry) when is_map(entry) do
    case blank_to_nil(Map.get(entry, :slug)) do
      nil ->
        case point(entry) do
          nil -> nil
          point -> point |> String.replace_prefix("vct:///workspaces/", "") |> blank_to_nil()
        end

      slug ->
        slug
    end
  end

  def slug(_entry), do: nil

  @doc """
  The row's PRIMARY label: the display `name` when non-blank, else the `slug`.

  Never falls back to the point or a repository path — a project row's primary
  identity is the project's name, never a location.
  """
  def name(entry) when is_map(entry), do: blank_to_nil(Map.get(entry, :name)) || slug(entry)
  def name(_entry), do: nil

  @doc """
  The workspace description, or nil when absent/blank.
  """
  def description(entry) when is_map(entry), do: blank_to_nil(Map.get(entry, :description))
  def description(_entry), do: nil

  @doc """
  The resolved members in STORED order (first = primary); `[]` for any other shape.
  """
  def members(entry) when is_map(entry) do
    case Map.get(entry, :members) do
      members when is_list(members) -> Enum.filter(members, &is_map/1)
      _ -> []
    end
  end

  def members(_entry), do: []

  @doc """
  The STORED member refs that resolve to nothing (a member's target need not exist).
  """
  def missing(entry) when is_map(entry), do: list(Map.get(entry, :missing))
  def missing(_entry), do: []

  @doc """
  The STORED member refs naming another workspace (never expanded: no nesting).
  """
  def nested(entry) when is_map(entry), do: list(Map.get(entry, :nested))
  def nested(_entry), do: []

  @doc """
  The row's SECONDARY line: the description when non-blank, else the ordered
  member repository names (ids for an unnamed member) joined with `" · "`,
  else nil.

  Never a repository path, so a row's second line stays readable prose.
  """
  def secondary(entry) do
    case description(entry) do
      nil -> member_summary(entry)
      description -> description
    end
  end

  @doc """
  A member's stable id, or nil.
  """
  def member_id(member) when is_map(member), do: blank_to_nil(Map.get(member, :id))
  def member_id(_member), do: nil

  @doc """
  A member's role (`"primary"` | `"member"`), defaulting to `"member"`.
  """
  def member_role(member) when is_map(member) do
    case Map.get(member, :role) do
      "primary" -> "primary"
      _ -> "member"
    end
  end

  def member_role(_member), do: "member"

  @doc """
  A member's display label: its resolved link name, else its id.
  """
  def member_label(member) when is_map(member) do
    blank_to_nil(Map.get(member, :name)) || member_id(member)
  end

  def member_label(_member), do: nil

  @doc """
  A member's resolved absolute OS path, or nil.
  """
  def member_path(member) when is_map(member), do: blank_to_nil(Map.get(member, :path))
  def member_path(_member), do: nil

  @doc """
  The PRIMARY member's resolved OS path (the first RESOLVED member in stored
  order), or nil.

  This is the project's repository root for the legacy single-repo facts
  (genesis.toml, worktree init script, dev commands).
  """
  def primary_path(entry) do
    entry
    |> members()
    |> Enum.map(&member_path/1)
    |> Enum.reject(&is_nil/1)
    |> List.first()
  end

  @doc """
  ONE displayable string for a stored member ref: a binary as-is, a map's
  `"point"` (else `"path"`) value, else `inspect/1`.
  """
  def ref_string(ref) when is_binary(ref), do: ref

  def ref_string(ref) when is_map(ref) do
    point = Map.get(ref, "point") || Map.get(ref, :point)
    path = Map.get(ref, "path") || Map.get(ref, :path)

    cond do
      is_binary(point) and point != "" -> point
      is_binary(path) and path != "" -> path
      true -> inspect(ref)
    end
  end

  def ref_string(ref), do: inspect(ref)

  defp member_summary(entry) do
    names =
      entry
      |> members()
      |> Enum.map(&member_label/1)
      |> Enum.reject(&is_nil/1)

    case names do
      [] -> nil
      names -> Enum.join(names, " · ")
    end
  end

  defp list(list) when is_list(list), do: list
  defp list(_other), do: []

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
