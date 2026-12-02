defmodule EvoGit.VCT.Backfill do
  @moduledoc """
  Idempotent BOOT backfill of legacy project links into single-member workspaces.

  Under the workspace model `vct:///projects/<n>` links stay the canonical
  registration of one PROJECT (a single git repository), while a workspace
  GROUPS one or more projects. This module bridges the two: every PROJECT link
  that no workspace references yet becomes a SINGLE-MEMBER workspace.

  ONE identity function feeds BOTH the slug and the display name — the
  repository directory basename (`Path.basename/1` of the link's OS path), else
  the link's normalized display name, else the project point's last segment — so
  a legacy link whose point and OS path disagree (`vct:///projects/foobar`
  bound to `/home/bill/Source/genesis`) becomes `vct:///workspaces/genesis`
  NAMED `genesis`, never a `foobar` workspace. The slug is that identity through
  `Table.point_segment/1` and the name is the identity verbatim, so the two can
  never disagree.

  A slug already occupied (an existing workspace point, or a spec planned
  earlier in the same pass) is DEDUPED, never skipped: the next project gets
  `<slug>-2`, then `<slug>-3`, …, so every uncovered project link ends up with a
  workspace. The numeric suffix stays outside the sanitized base, so a deduped
  slug is still a legal workspace point.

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
  `EvoGit.VCT.Links.load_table/1` is the decoding step that turns raw
  STRING-KEYED `EvoGit.Store` rows into them. A non-`%Link{}` element is
  ignored (never raised on), and a non-list input plans nothing.

  Returns a list of `%{slug: String.t(), point: String.t(), name: String.t(),
  members: [member_ref()]}` in project-link table order. `slug` and `name` come
  from ONE identity (repository basename, else normalized link name, else point
  segment), the slug through `Table.point_segment/1`. A project link is already
  covered when ANY workspace member names it — by point or by normalized OS
  path, through the stored ref itself or through the link it resolves to — so a
  repository that is already a member of any workspace is never backfilled a
  second time. An occupied slug is deduped (`<slug>-2`, `<slug>-3`, …) rather
  than skipped.
  """
  @spec plan(term()) :: [map()]
  def plan(links) when is_list(links),
    do: links |> plan_entries() |> Enum.map(fn {_link, spec} -> spec end)

  def plan(_links), do: []

  @doc """
  Applies the plan to `links`, APPENDING one workspace `%Link{}` per spec.

  Like `plan/1`, input must be a list of ALREADY-DECODED `%EvoGit.VCT.Link{}`
  structs (`EvoGit.VCT.Links.load_table/1` decodes raw store rows); a
  non-`%Link{}` element is ignored, and a non-list input is returned unchanged
  with `false`.

  Builds each workspace with `kind: "workspace"`, `path: nil`, no description
  and the SOURCE project link's `last_opened_at` (so a backfilled workspace
  keeps its recency ordering; `nil` stays `nil`), and skips a spec whose point
  already exists. Returns `{links, changed?}`; re-running on its own output is
  the strict no-op `{links, false}`.
  """
  @spec apply(term()) :: {term(), boolean()}
  def apply(links) when is_list(links) do
    Enum.reduce(plan_entries(links), {links, false}, fn {source, spec}, {acc, changed?} ->
      if Table.find_by_point(acc, spec.point) do
        {acc, changed?}
      else
        {acc ++ [to_link(spec, source)], true}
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

  # Each entry pairs the source project link with its spec, so `apply/1` can
  # carry facts the spec map does not expose (`last_opened_at`) without widening
  # the documented spec shape.
  defp plan_entries(links) do
    initial = %{
      points: MapSet.new(),
      paths: MapSet.new(),
      slugs: occupied_slugs(links),
      entries: []
    }

    state =
      links
      |> Table.workspace_links()
      |> Enum.reduce(initial, &absorb_workspace(links, &1, &2))

    {entries, _state} =
      links
      |> Table.project_links()
      |> Enum.reduce({[], state}, fn link, {entries, acc} ->
        if covered?(link, acc) do
          {entries, acc}
        else
          {spec, entry_state} = plan_one(link, acc)
          {[{link, spec} | entries], entry_state}
        end
      end)

    Enum.reverse(entries)
  end

  defp plan_one(%Link{} = link, state) do
    base = identity(link)
    {slug, state} = unique_slug(base, state)
    spec = spec(link, base, slug, workspace_point(slug))

    {spec, absorb_spec(spec, state)}
  end

  # ONE identity for the slug AND the name: the repository directory basename,
  # else the link's normalized display name, else the point's last segment. A
  # renamed/moved repo therefore gets a workspace named after the DIRECTORY it
  # actually points at, and a legacy point that disagrees with the path never
  # produces a mismatched slug/name pair.
  defp identity(%Link{} = link) do
    repo_basename(link.path) || Table.normalize_name(link.name) ||
      Table.point_segment(VctPath.last_segment(link.point))
  end

  # A collision never drops a project: the same identity gets `-2`, `-3`, … The
  # suffix stays OUTSIDE the sanitized base, and `Table.point_segment/1` on the
  # deduped string is idempotent, so it is still a legal workspace slug.
  defp unique_slug(base, state), do: dedupe_slug(Table.point_segment(base), state, 1)

  defp dedupe_slug(slug, state, counter) do
    candidate = if counter == 1, do: slug, else: slug <> "-" <> Integer.to_string(counter)

    if MapSet.member?(state.slugs, candidate) do
      dedupe_slug(slug, state, counter + 1)
    else
      {candidate, state}
    end
  end

  defp workspace_point(slug),
    do: VctPath.format(VctPath.join(VctPath.workspaces(), slug))

  # The display name and the primary member's id share ONE base. Member ids are
  # STABLE, so they are sanitized exactly once, here.
  defp spec(%Link{} = link, base, slug, point) do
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

  defp repo_basename(path) when is_binary(path) do
    case Path.basename(path) do
      "" -> nil
      base -> base
    end
  end

  defp repo_basename(_path), do: nil

  defp to_link(spec, %Link{} = source) do
    %Link{
      kind: "workspace",
      path: nil,
      point: spec.point,
      name: spec.name,
      description: nil,
      members: spec.members,
      last_opened_at: source.last_opened_at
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
