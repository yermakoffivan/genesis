defmodule EvoDashWeb.ProjectComponents.Workspace do
  @moduledoc """
  Pure, TOTAL helpers over ONE flat workspace entry map.

  A workspace groups one or more projects (`docs/workspace-model.md` §1), so
  every workspace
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
  `role` or a non-list member collection renders instead of raising, and BOTH
  key shapes are accepted (the core's entry members are atom-keyed; a
  JSON-restored one is string-keyed). `%EvoGit.VCT.Link{}` structs (atom keys)
  read the same way.
  No function does I/O, none calls gettext and none raises.
  The member entry readers are owned by `EvoDashWeb.ProjectsLive.Workspace` and
  delegated from here.
  """

  alias EvoDashWeb.ProjectsLive.Workspace, as: Entry

  @doc """
  The workspace's canonical point (`vct:///workspaces/<slug>`), or nil.
  """
  def point(entry) when is_map(entry), do: blank_to_nil(field(entry, :point))
  def point(_entry), do: nil

  @doc """
  The workspace slug (the point's last segment), or nil.
  """
  def slug(entry) when is_map(entry) do
    case blank_to_nil(field(entry, :slug)) do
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

  Never falls back to the point or a repository path — a workspace row's primary
  identity is the workspace's name, never a location.
  """
  def name(entry) when is_map(entry), do: blank_to_nil(field(entry, :name)) || slug(entry)
  def name(_entry), do: nil

  @doc """
  The workspace description, or nil when absent/blank.
  """
  defdelegate description(entry), to: Entry

  @doc """
  The resolved members in STORED order (first = primary); `[]` for any other shape.
  """
  defdelegate members(entry), to: Entry

  @doc """
  The STORED member refs that resolve to nothing (a member's target need not exist).
  """
  defdelegate missing(entry), to: Entry

  @doc """
  The STORED member refs naming another workspace (never expanded: no nesting).
  """
  defdelegate nested(entry), to: Entry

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
  defdelegate member_id(member), to: Entry

  @doc """
  A member's role (`"primary"` | `"member"`), defaulting to `"member"`.
  """
  defdelegate member_role(member), to: Entry

  @doc """
  A member's display label: its resolved link name, else its id, else its point.
  """
  defdelegate member_label(member), to: Entry

  @doc """
  A member's resolved absolute OS path, or nil.
  """
  defdelegate member_path(member), to: Entry

  @doc """
  A member's VCT point, or nil.
  """
  defdelegate member_point(member), to: Entry

  @doc """
  A member's dense secondary fact: resolved OS path joined with its VCT point,
  else either alone, else nil.
  """
  defdelegate member_detail(member), to: Entry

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

  # TOTAL field reader over a map: the atom key wins, the string-key form is
  # the fallback (a JSON-restored entry is string-keyed). Structs carry atom
  # keys only. Callers guard the non-map shapes themselves.
  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
