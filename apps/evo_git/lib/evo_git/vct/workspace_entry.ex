defmodule EvoGit.VCT.WorkspaceEntry do
  @moduledoc """
  Internal, PURE workspace projections for `EvoGit.VCT`.

  This module owns the ONE member-normalization pass a persisted workspace needs
  on READ, plus the flat entries `EvoGit.VCT.workspace_entries/1,2` return.

  A stored ref may be legacy (no `"id"`/`"role"`) or hand-written, so
  `normalize_members/2` is LENIENT: it keeps a stored non-blank `"id"` and a
  stored `"primary"`/`"member"` role verbatim, and otherwise derives them
  deterministically in stored order — the id from the resolved member link's OS
  path basename, else the ref's own path basename, else the point's last
  segment (sanitized, `-2`/`-3` suffixed on collision); the role by position
  (index 0 is `"primary"`). Entries, `EvoGit.VCT.Workspaces` and
  `EvoGit.VCT.Materialize` share it, so they always agree.

  Nothing here touches a process or the filesystem beyond
  `EvoGit.VCT.Path.physical_path/2` (which never probes): a member's target
  need not exist, and a missing member is reported, never dropped.
  """

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table

  @doc false
  @spec normalize_members([Link.t()] | term(), [term()] | term()) :: [Link.member_ref()]
  def normalize_members(links, members) when is_list(members) do
    links = if is_list(links), do: links, else: []

    {normalized, _seen} =
      members
      |> Enum.with_index()
      |> Enum.map_reduce(MapSet.new(), fn {ref, index}, seen ->
        id = member_id(links, ref, seen)
        seen = MapSet.put(seen, id)
        role = member_role(ref, index)

        {%{
           "id" => id,
           "role" => role,
           "point" => fetch_string(ref, "point"),
           "path" => fetch_string(ref, "path")
         }, seen}
      end)

    normalized
  end

  def normalize_members(_links, _members), do: []

  @doc false
  @spec resolve([Link.t()] | term(), Link.t()) :: %{
          workspace: Link.t() | nil,
          members: [{Link.t(), Link.member_ref()}],
          missing: [Link.member_ref()],
          nested: [Link.member_ref()]
        }
  def resolve(links, %Link{members: members} = workspace) do
    refs = normalize_members(links, members)

    {resolved, missing, nested} =
      Enum.reduce(refs, {[], [], []}, fn ref, {resolved, missing, nested} ->
        case Table.member_link(links, ref) do
          {:ok, link} -> {[{link, ref} | resolved], missing, nested}
          :missing -> {resolved, [ref | missing], nested}
          :nested -> {resolved, missing, [ref | nested]}
        end
      end)

    %{
      workspace: workspace,
      members: Enum.reverse(resolved),
      missing: Enum.reverse(missing),
      nested: Enum.reverse(nested)
    }
  end

  def resolve(_links, _workspace),
    do: %{workspace: nil, members: [], missing: [], nested: []}

  @doc false
  @spec entry([Link.t()] | term(), Link.t(), String.t() | term()) :: map()
  def entry(links, %Link{} = workspace, vct_dir) do
    resolution = resolve(links, workspace)

    %{
      slug: slug(workspace),
      name: workspace.name,
      description: workspace.description,
      point: workspace.point,
      path: entry_path(vct_dir, workspace.point),
      members: Enum.map(resolution.members, fn {link, ref} -> member_entry(link, ref) end),
      missing: resolution.missing,
      nested: resolution.nested
    }
  end

  def entry(_links, _workspace, _vct_dir), do: %{}

  @doc false
  @spec slug(Link.t()) :: String.t() | nil
  def slug(%Link{} = link), do: Link.slug(link)
  def slug(_link), do: nil

  ## Entry helpers

  defp entry_path(vct_dir, point) do
    case VctPath.physical_path(vct_dir, point) do
      {:ok, dir} -> dir
      {:error, _reason} -> nil
    end
  end

  defp member_entry(%Link{} = link, ref) do
    %{
      id: ref["id"],
      role: ref["role"],
      name: link.name,
      path: link.path,
      point: link.point || ref["point"]
    }
  end

  ## Id / role derivation

  defp member_id(links, ref, seen) do
    case fetch_string(ref, "id") do
      id when is_binary(id) and id != "" ->
        # A stored id is STABLE: keep it verbatim (never re-sanitize) unless it
        # is only whitespace.
        if String.trim(id) != "", do: id, else: mint_member_id(links, ref, seen)

      _missing ->
        mint_member_id(links, ref, seen)
    end
  end

  defp mint_member_id(links, ref, seen) do
    {id, _seen} =
      Link.dedupe_member_id(Link.sanitize_member_id(read_member_base(links, ref)), seen)

    id
  end

  # READ derivation: the resolved member link's OS path basename when it
  # resolves to a link WITH a path, else the ref's own path basename, else the
  # point's last segment.
  defp read_member_base(links, ref) do
    case Table.member_link(links, ref) do
      {:ok, %Link{path: path}} when is_binary(path) and path != "" ->
        Table.path_basename(path)

      _missing_or_nested ->
        ref_base(ref)
    end
  end

  defp ref_base(ref) do
    case fetch_string(ref, "path") do
      path when is_binary(path) and path != "" -> Table.path_basename(path)
      _missing -> point_segment(fetch_string(ref, "point"))
    end
  end

  defp point_segment(point) when is_binary(point) do
    case VctPath.parse(point) do
      {:ok, %VctPath{segments: segments}} -> List.last(segments)
      {:error, _reason} -> nil
    end
  end

  defp point_segment(_point), do: nil

  defp member_role(ref, index) do
    case fetch_string(ref, "role") do
      "primary" -> "primary"
      "member" -> "member"
      _missing -> if index == 0, do: "primary", else: "member"
    end
  end

  ## Ref reading

  defp fetch_string(ref, key) when is_map(ref) do
    case Map.fetch(ref, key) do
      {:ok, value} -> string_or_nil(value)
      :error -> string_or_nil(atom_value(ref, key))
    end
  end

  defp fetch_string(_ref, _key), do: nil

  defp atom_value(ref, "id"), do: Map.get(ref, :id)
  defp atom_value(ref, "role"), do: Map.get(ref, :role)
  defp atom_value(ref, "point"), do: Map.get(ref, :point)
  defp atom_value(ref, "path"), do: Map.get(ref, :path)
  defp atom_value(_ref, _key), do: nil

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil
end
