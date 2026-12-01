defmodule EvoGit.VCT.Backfill do
  @moduledoc """
  Idempotent BOOT backfill of legacy project links into single-member workspaces.

  Under the workspace model a project IS a workspace, while `vct:///projects/<n>`
  links stay the canonical registration of one repository. This module bridges
  the two: every PROJECT link that no workspace references yet becomes a
  SINGLE-MEMBER workspace whose `slug` is the project point's last SEGMENT (the
  same `Table.point_segment/1`-sanitized spelling a workspace point uses) and
  whose `name` is its repository directory basename.

  Everything here is PURE and process-free (`plan/1` reads no clock and touches
  no filesystem beyond `Path.basename/1` string work), so `EvoGit.VCT.init/1`
  can run it before its ONE persist. `apply/1` is a strict no-op on its own
  output: a planned member covers its project link, so re-running the backfill
  appends nothing and reports `false`. `apply_safe/1` is the boot entry point —
  the backfill must never be able to fail boot.
  """

  require Logger

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.WorkspaceEntry

  @workspace_prefix "workspaces"

  @doc """
  Plans one single-member workspace spec per UNCOVERED project link.

  Input must be a list of ALREADY-DECODED `%EvoGit.VCT.Link{}` structs:
  `EvoGit.VCT.Links.load_links/1` is the decoding step that turns raw
  STRING-KEYED `EvoGit.Store` rows into them. A non-`%Link{}` element is
  ignored (never raised on), and a non-list input plans nothing.

  Returns a list of `%{slug: String.t(), point: String.t(), name: String.t(),
  members: [member_ref()]}` in project-link table order. A project link is
  already covered when ANY workspace member names it — by point or by normalized
  OS path, through the stored ref itself or through the link it resolves to — so
  a repository that is already a member of any workspace is never backfilled a
  second time. A slug already occupied by a link under
  `vct:///workspaces/<slug>` (including a spec planned earlier in the same pass)
  is skipped rather than rewritten.
  """
  @spec plan(term()) :: [map()]
  def plan(links) when is_list(links) do
    initial = %{
      points: MapSet.new(),
      paths: MapSet.new(),
      slugs: occupied_slugs(links),
      specs: []
    }

    state =
      links
      |> Table.workspace_links()
      |> Enum.reduce(initial, &absorb_workspace(links, &1, &2))

    {specs, _state} =
      links
      |> Table.project_links()
      |> Enum.reduce({[], state}, fn link, {specs, acc} ->
        cond do
          covered?(link, acc) -> {specs, acc}
          true -> plan_one(link, specs, acc)
        end
      end)

    Enum.reverse(specs)
  end

  def plan(_links), do: []

  @doc """
  Applies the plan to `links`, APPENDING one workspace `%Link{}` per spec.

  Like `plan/1`, input must be a list of ALREADY-DECODED `%EvoGit.VCT.Link{}`
  structs (`EvoGit.VCT.Links.load_links/1` decodes raw store rows); a
  non-`%Link{}` element is ignored, and a non-list input is returned unchanged
  with `false`.

  Builds each workspace with `kind: "workspace"`, `path: nil`, no description
  and `last_opened_at: nil`, and skips a spec whose point already exists.
  Returns `{links, changed?}`; re-running on its own output is the strict no-op
  `{links, false}`.
  """
  @spec apply(term()) :: {term(), boolean()}
  def apply(links) when is_list(links) do
    Enum.reduce(plan(links), {links, false}, fn spec, {acc, changed?} ->
      if Table.find_by_point(acc, spec.point) do
        {acc, changed?}
      else
        {acc ++ [to_link(spec)], true}
      end
    end)
  end

  def apply(links), do: {links, false}

  @doc """
  Runs `apply/1` behind ONE rescue boundary, for boot.

  A backfill failure is logged once and answers `{links, false}` so the link
  table stays usable and boot never fails.
  """
  @spec apply_safe(term()) :: {term(), boolean()}
  def apply_safe(links) do
    apply(links)
  rescue
    # Boot must never fail because the backfill raised; the link table stays usable.
    error ->
      Logger.warning("VCT: workspace backfill failed: #{Exception.message(error)}")
      {links, false}
  end

  ## Planning

  defp plan_one(%Link{} = link, specs, state) do
    slug = slug_for(link)
    point = workspace_point(slug)

    if MapSet.member?(state.slugs, slug) do
      {specs, state}
    else
      spec = spec(link, slug, point)
      {[spec | specs], absorb_spec(spec, state)}
    end
  end

  defp slug_for(%Link{point: point}), do: Table.point_segment(VctPath.last_segment(point))

  defp workspace_point(slug),
    do: VctPath.format(VctPath.join(VctPath.workspaces(), slug))

  # The display name and the primary member's id share ONE base: the repository
  # directory basename when the link has a usable path, else the link's
  # normalized display name, else the point's last segment. Member ids are
  # STABLE, so they are sanitized exactly once, here.
  defp spec(%Link{} = link, slug, point) do
    base = base_name(link) || slug

    %{
      slug: slug,
      point: point,
      name: base,
      members: [
        %{
          "id" => Link.sanitize_member_id(base),
          "role" => "primary",
          "point" => link.point,
          "path" => link.path
        }
      ]
    }
  end

  defp base_name(%Link{path: path, name: name, point: point}) do
    case repo_basename(path) do
      nil ->
        case Table.normalize_name(name) do
          nil -> VctPath.last_segment(point)
          normalized -> normalized
        end

      base ->
        base
    end
  end

  defp repo_basename(path) when is_binary(path) do
    case Path.basename(path) do
      "" -> nil
      base -> base
    end
  end

  defp repo_basename(_path), do: nil

  defp to_link(spec) do
    %Link{
      kind: "workspace",
      path: nil,
      point: spec.point,
      name: spec.name,
      description: nil,
      members: spec.members,
      last_opened_at: nil
    }
  end

  ## Coverage

  # The slugs a workspace point already occupies, keyed by the FIRST segment
  # below `workspaces` so a nested point also occupies its ancestor's slug.
  defp occupied_slugs(links) do
    Enum.reduce(links, MapSet.new(), fn
      %Link{point: point}, acc ->
        case VctPath.parse(point) do
          {:ok, %VctPath{segments: [@workspace_prefix, slug | _rest]}} ->
            MapSet.put(acc, slug)

          _other ->
            acc
        end

      _other, acc ->
        acc
    end)
  end

  defp absorb_workspace(links, %Link{members: members}, state) do
    links
    |> WorkspaceEntry.normalize_members(members)
    |> Enum.reduce(state, &absorb_ref(links, &1, &2))
  end

  defp absorb_workspace(_links, _workspace, state), do: state

  defp absorb_ref(links, ref, state) do
    state
    |> absorb_point(member_value(ref, "point"))
    |> absorb_path(member_value(ref, "path"))
    |> absorb_resolved(links, ref)
  end

  defp absorb_resolved(state, links, ref) do
    case Table.member_link(links, ref) do
      {:ok, %Link{} = member} ->
        state
        |> absorb_point(member.point)
        |> absorb_path(member.path)

      _missing_or_nested ->
        state
    end
  end

  defp absorb_spec(spec, state) do
    state = %{state | slugs: MapSet.put(state.slugs, spec.slug)}

    Enum.reduce(spec.members, state, fn ref, acc ->
      acc
      |> absorb_point(member_value(ref, "point"))
      |> absorb_path(member_value(ref, "path"))
    end)
  end

  defp absorb_point(state, point) when is_binary(point),
    do: %{state | points: MapSet.put(state.points, point)}

  defp absorb_point(state, _point), do: state

  defp absorb_path(state, path) when is_binary(path),
    do: %{state | paths: MapSet.put(state.paths, Table.normalize_os_path(path))}

  defp absorb_path(state, _path), do: state

  defp covered?(%Link{} = link, state) do
    covered_point?(link.point, state) or covered_path?(link.path, state)
  end

  defp covered_point?(point, state) when is_binary(point),
    do: MapSet.member?(state.points, point)

  defp covered_point?(_point, _state), do: false

  defp covered_path?(path, state) when is_binary(path),
    do: MapSet.member?(state.paths, Table.normalize_os_path(path))

  defp covered_path?(_path, _state), do: false

  defp member_value(ref, key) when is_map(ref), do: Map.get(ref, key)
  defp member_value(_ref, _key), do: nil
end
