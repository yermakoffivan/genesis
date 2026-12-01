defmodule EvoGit.VCT.Table do
  @moduledoc """
  Table operations for the Virtual Context Tree (VCT) link list.

  The GenServer in `EvoGit.VCT` owns I/O (persistence, broadcasting, the global
  context file and its git history); the rules that operate on a link LIST live
  here so they can be reasoned about — and tested — without a process, a data
  directory or a JSON file. A link is pure metadata: none of these functions
  ever creates, moves or requires a directory (see `EvoGit.VCT.Link`).

  Link identity rules:

    * an OS path is normalized (trimmed, trailing separators removed) and
      compared separator-insensitively, so Windows `\\` paths and POSIX `/` paths
      both work;
    * registering an already-linked OS path is idempotent and keeps the existing
      VCT point (a point never churns under a stable path) — EXCEPT when that
      point is RESERVED (a system link): the row is then re-pointed onto a
      fresh unique `vct:///projects/<basename>[-N]` point, so opening the OS path
      a system link happens to hold yields a real, listable project instead of
      one that silently never appears;
    * registering a NEW OS path whose display name and basename match a link
      whose recorded OS path no longer EXISTS re-points that link instead of
      accumulating a second point (portability across machines) — this is the
      only place a filesystem probe happens;
    * every other registration gets a deduplicated
      `vct:///projects/<basename>[-N]` point.

  Points are unique within a table; `unique_point/2` enforces that.

  ## Project links vs reserved (system) links

  A point is a PROJECT link exactly when it carries at least two segments and
  the first one is `"projects"` (`vct:///projects/<name>` and anything nested
  below it). Everything else — `vct:///`, `vct:///projects` (no name), and any
  other top-level namespace such as `vct:///genesis-source` — is a RESERVED
  (system) link: it is not part of the user's project list, it is never
  forgotten through `EvoGit.VCT.forget/1`, and `enforce_cap/2` never evicts it.

  A project link's OS path is never taken over by a system link: the boot-time
  `:system_links` merge (`EvoGit.VCT.Links.merge_system_links/2`) refuses to
  move a path a project link owns, while `ensure_link/4` itself stays
  point-first (the DELIBERATE runtime override path) and `register/4` re-points a
  RESERVED row to a project point when a user opens that path.

  ## Workspace links

  A WORKSPACE link is a third, orthogonal kind: a point below
  `vct:///workspaces/<slug>` whose row carries `kind: "workspace"`, `path: nil`
  and an ordered `members` list (see `EvoGit.VCT.Link`). A workspace is a pure
  grouping point, so it is neither a PROJECT link nor a RESERVED one: the cap
  never evicts it, it never counts against the cap, and `find_by_os_path/2` /
  `link_for_path/2` never return it (it owns no OS path). Workspaces never
  nest: a workspace point is refused as a workspace member.

  The ONE namespace definition is `project_link?/1` / `workspace_point?/1` /
  `reserved?/1` — all POINT-based; `kind` is a storage-class label and never
  expresses that split.
  """

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path, as: VctPath

  @typedoc """
  A mutation-rule failure of this module.

  Exactly the reasons the pure rules return: `:invalid_point` (an unparseable
  point, or a workspace point where a file link is required — both via
  `VctPath.canonical/1` / `reject_workspace_point/1` / `require_workspace_point/1`),
  `:invalid_path` (a blank or non-binary OS path), `:invalid_links` (a non-list
  link table) and `:not_found` (a removal that matched no link).
  """
  @type link_error :: :invalid_point | :invalid_path | :invalid_links | :not_found

  @projects_prefix VctPath.projects()

  ## Path normalization

  @doc """
  Normalizes an absolute OS path for link identity.

  Trims surrounding whitespace and trailing separators. A root path stays a
  root (`"/"`, `"C:\\"`), so two spellings of the same directory compare equal.
  The path itself is otherwise kept as given (no symlink resolution, no
  `Path.expand/1`) — a link's OS path need not exist.
  """
  @spec normalize_os_path(String.t()) :: String.t()
  def normalize_os_path(path) when is_binary(path) do
    path
    |> String.trim()
    |> trim_trailing_separators()
    |> restore_root()
  end

  defp trim_trailing_separators(path) do
    trimmed = path |> String.trim_trailing("/") |> String.trim_trailing("\\")
    if trimmed == path, do: path, else: trim_trailing_separators(trimmed)
  end

  defp restore_root(""), do: "/"

  defp restore_root(<<letter, ?:>>) when letter in ?a..?z or letter in ?A..?Z,
    do: <<letter, ?:>> <> "\\"

  defp restore_root(path), do: path

  @doc """
  Returns the separator-normalized comparison form of a path.

  Backslashes become `/`, repeated separators collapse and a trailing separator
  is dropped, so `/a/b/` and `/a/b` (and `C:\\a\\b` vs `C:/a/b`) compare equal.
  Used for identity and prefix matching only — never for display or I/O.
  """
  @spec comparison_form(String.t()) :: String.t()
  def comparison_form(path) when is_binary(path) do
    path
    |> String.replace("\\", "/")
    |> String.replace(~r{/+}, "/")
    |> String.trim_trailing("/")
    |> case do
      "" -> "/"
      form -> form
    end
  end

  @doc """
  Returns the display basename of an OS path (both separator styles).
  """
  @spec path_basename(String.t()) :: String.t()
  def path_basename(path) when is_binary(path),
    do: path |> comparison_form() |> Path.basename()

  @doc """
  Returns the display name for an OS path: its basename, or `"root"` for the
  degenerate root (`path_basename/1` normalizes a blank path to `"/"`, whose
  basename is `""`).
  """
  @spec display_name(String.t()) :: String.t()
  def display_name(path) when is_binary(path) do
    case path_basename(path) do
      "" -> "root"
      name -> name
    end
  end

  @doc """
  Normalizes a user-supplied display name: blank (or non-binary) becomes `nil`.
  """
  @spec normalize_name(term()) :: String.t() | nil
  def normalize_name(name) when is_binary(name) do
    if String.trim(name) == "", do: nil, else: String.trim(name)
  end

  def normalize_name(_name), do: nil

  @doc """
  Normalizes a workspace description: blank (or non-binary) becomes `nil`.
  """
  @spec normalize_description(term()) :: String.t() | nil
  def normalize_description(description) when is_binary(description) do
    if String.trim(description) == "", do: nil, else: String.trim(description)
  end

  def normalize_description(_description), do: nil

  ## Reserved (system) vs project links

  @doc """
  Returns `true` when `point` is a PROJECT link point.

  A project link sits in the `projects` namespace with a name:
  `vct:///projects/<name>` (and anything nested below it). Accepts a canonical
  point string or an `EvoGit.VCT.Path`; TOTAL — an unparseable or non-path
  input is not a project link (`false`).
  """
  @spec project_link?(VctPath.t() | String.t() | term()) :: boolean()
  def project_link?(point) do
    case point_segments(point) do
      {:ok, ["projects", _name | _rest]} -> true
      _other -> false
    end
  end

  @doc """
  Returns `true` when `point` is a WORKSPACE link point
  (`vct:///workspaces/<name>` and anything nested below it).

  A workspace point is a pure grouping point: it has no OS path, it is not a
  project link and it is not a reserved (system) link. TOTAL — `nil`, garbage,
  `vct:///workspaces` (no name) and `vct:///projects/foo` are all `false`,
  never a raise.
  """
  @spec workspace_point?(VctPath.t() | String.t() | term()) :: boolean()
  def workspace_point?(point) do
    case point_segments(point) do
      {:ok, ["workspaces", _name | _rest]} -> true
      _other -> false
    end
  end

  @doc """
  Returns `true` when `point` is RESERVED — a system link outside both
  `vct:///projects/<name>` and `vct:///workspaces/<name>` (`vct:///`,
  `vct:///projects`, `vct:///<namespace>`).

  Reserved links are never listed as projects, never forgotten and never
  evicted by the cap. A WORKSPACE point is NOT reserved (it has its own rules).
  TOTAL: an unparseable or non-path input is NOT reserved (`false`), so a caller
  can distinguish "reserved" from "not a point at all".
  """
  @spec reserved?(VctPath.t() | String.t() | term()) :: boolean()
  def reserved?(point) do
    case point_segments(point) do
      {:ok, segments} ->
        not project_segments?(segments) and not workspace_segments?(segments)

      :error ->
        false
    end
  end

  @doc """
  Keeps only the PROJECT links of a link list, preserving order.
  """
  @spec project_links([Link.t()]) :: [Link.t()]
  def project_links(links) when is_list(links), do: Enum.filter(links, &project_entry?/1)
  def project_links(_links), do: []

  @doc """
  Keeps only the WORKSPACE links of a link list, preserving order.

  TOTAL: a non-list is `[]`.
  """
  @spec workspace_links([Link.t()]) :: [Link.t()]
  def workspace_links(links) when is_list(links), do: Enum.filter(links, &workspace_entry?/1)
  def workspace_links(_links), do: []

  defp project_entry?(%Link{point: point}), do: project_link?(point)
  defp project_entry?(_link), do: false

  defp workspace_entry?(%Link{point: point}), do: workspace_point?(point)
  defp workspace_entry?(_link), do: false

  defp project_segments?(["projects", _name | _rest]), do: true
  defp project_segments?(_segments), do: false

  defp workspace_segments?(["workspaces", _name | _rest]), do: true
  defp workspace_segments?(_segments), do: false

  defp point_segments(%VctPath{segments: segments}) when is_list(segments), do: {:ok, segments}

  defp point_segments(point) when is_binary(point) do
    case VctPath.parse(point) do
      {:ok, parsed} -> {:ok, parsed.segments}
      {:error, _reason} -> :error
    end
  end

  defp point_segments(_point), do: :error

  ## Queries

  @doc """
  Finds a link by its canonical VCT point.
  """
  @spec find_by_point([Link.t()], String.t()) :: Link.t() | nil
  def find_by_point(links, point) when is_list(links) and is_binary(point),
    do: Enum.find(links, &(&1.point == point))

  def find_by_point(_links, _point), do: nil

  @doc """
  Finds a link by OS path (normalized, separator-insensitive).

  Links without an OS path (a workspace) are SKIPPED, so a workspace is never
  returned and never raises here.
  """
  @spec find_by_os_path([Link.t()], String.t()) :: Link.t() | nil
  def find_by_os_path(links, os_path) when is_list(links) and is_binary(os_path) do
    target = comparison_form(normalize_os_path(os_path))
    Enum.find(links, &(&1 |> link_path() |> path_equal?(target)))
  end

  def find_by_os_path(_links, _os_path), do: nil

  @doc """
  Returns the link containing `os_path` — the LONGEST matching OS-path prefix.

  Matching respects a path boundary (`/a/b` matches `/a/b/c` but not `/a/bc`)
  and compares separator-insensitively, so Windows paths work. Links without
  an OS path (a workspace) are SKIPPED, so a workspace never owns a path and
  never raises here. `nil` when no link contains the path.
  """
  @spec link_for_path([Link.t()], String.t() | nil) :: Link.t() | nil
  def link_for_path(links, os_path) when is_list(links) and is_binary(os_path) do
    target = comparison_form(normalize_os_path(os_path))

    links
    |> Enum.filter(fn link -> prefix?(prefix_form(link_path(link)), target) end)
    |> Enum.max_by(fn link -> byte_size(prefix_form(link_path(link))) end, fn -> nil end)
  end

  def link_for_path(_links, _os_path), do: nil

  defp link_path(%Link{path: path}) when is_binary(path), do: path
  defp link_path(_link), do: nil

  defp path_equal?(nil, _target), do: false
  defp path_equal?(path, target) when is_binary(path), do: comparison_form(path) == target

  # A link with no OS path can never be a prefix: give it an EMPTY comparison
  # form (and a zero byte size) so the filter drops it instead of raising.
  defp prefix_form(nil), do: ""
  defp prefix_form(path) when is_binary(path), do: comparison_form(path)

  defp prefix?("", _target), do: false

  defp prefix?(prefix, target) do
    cond do
      prefix == "/" -> String.starts_with?(target, "/")
      target == prefix -> true
      true -> String.starts_with?(target, prefix <> "/")
    end
  end

  ## Workspace membership

  @doc """
  Resolves ONE workspace member ref to the link it names.

  POINT-first: the member's `point` is looked up with `find_by_point/2` and only
  when it does not resolve is its exact normalized OS `path` looked up with
  `find_by_os_path/2`. Returns:

    * `{:ok, link}` — a resolved non-workspace (git) link;
    * `:nested` — the member resolved to a WORKSPACE (never expanded; workspaces
      do not nest);
    * `:missing` — nothing resolves (including an unusable member ref) — a
      member's target need not exist.

  Resolution is deliberately LENIENT (a ref is read as a raw `point`/`path`
  pair, not validated as a new member): a hand-written or legacy row that names
  a workspace still answers `:nested` instead of being flattened.
  """
  @spec member_link([Link.t()], term()) :: {:ok, Link.t()} | :missing | :nested
  def member_link(links, ref) when is_list(links) do
    case lookup_member_link(links, ref) do
      %Link{} = link -> if workspace_entry?(link), do: :nested, else: {:ok, link}
      nil -> :missing
    end
  end

  def member_link(_links, _ref), do: :missing

  defp lookup_member_link(links, ref) do
    case point_find(links, member_ref_point(ref)) do
      %Link{} = link -> link
      nil -> os_path_find(links, member_ref_path(ref))
    end
  end

  # Resolution reads the raw ref (either key spelling) and is lenient: a value
  # that cannot be used simply never resolves.
  defp member_ref_point(ref) do
    case fetch_ref(ref, "point") do
      %VctPath{} = point ->
        VctPath.format(point)

      point when is_binary(point) ->
        case VctPath.parse(point) do
          {:ok, parsed} -> VctPath.format(parsed)
          {:error, _reason} -> nil
        end

      _other ->
        nil
    end
  end

  defp member_ref_path(ref) do
    case fetch_ref(ref, "path") do
      path when is_binary(path) ->
        if String.trim(path) == "", do: nil, else: normalize_os_path(path)

      _other ->
        nil
    end
  end

  defp fetch_ref(ref, "point") when is_map(ref), do: Map.get(ref, "point") || Map.get(ref, :point)
  defp fetch_ref(ref, "path") when is_map(ref), do: Map.get(ref, "path") || Map.get(ref, :path)
  defp fetch_ref(_ref, _key), do: nil

  defp point_find(_links, nil), do: nil
  defp point_find(links, point) when is_binary(point), do: find_by_point(links, point)

  defp os_path_find(_links, nil), do: nil
  defp os_path_find(links, path) when is_binary(path), do: find_by_os_path(links, path)

  @doc """
  Splits a member list into the refs that are USABLE and the ones that are not
  — the ONE documented member policy: **keep every resolvable member and report
  the unusable ones**.

  Each element is normalized INDIVIDUALLY with `EvoGit.VCT.Link.member/1`
  (which canonicalizes a point, normalizes an OS path and refuses a workspace
  point). Returns `{valid, invalid}`:

    * `valid` — the normalized `t:EvoGit.VCT.Link.member_ref/0` maps, in
      stored order;
    * `invalid` — the refs that did not normalize, in stored order and in their
      STORED form (unmodified, so a caller can report exactly what was stored).

  A single unusable ref never hides its siblings. `{[], []}` for a non-list.
  A member's target need not exist — that is resolution's concern, not this
  split.
  """
  @spec member_refs(term()) :: {[Link.member_ref()], [term()]}
  def member_refs(members) when is_list(members) do
    {valid, invalid} =
      Enum.reduce(members, {[], []}, fn ref, {valid, invalid} ->
        case Link.member(ref) do
          {:ok, normalized} -> {[normalized | valid], invalid}
          {:error, _reason} -> {valid, [ref | invalid]}
        end
      end)

    {Enum.reverse(valid), Enum.reverse(invalid)}
  end

  def member_refs(_members), do: {[], []}

  @doc """
  Returns the WORKSPACE links whose membership covers `point` and/or `os_path`,
  in input order (the caller sorts).

  A workspace matches when ANY of its members:

    * carries `point` (`point` is `nil` → this clause never matches);
    * carries a path that equals `os_path` once both are in
      `comparison_form/1` form (`os_path` is `nil`, or the member has no path →
      this clause never matches);
    * resolves through `member_link/2` to a link whose point is `point`.

  Membership follows `member_refs/1`'s policy: every resolvable member counts,
  so ONE unusable ref never hides the rest, and a member's target need not
  exist. TOTAL: a non-list is `[]`.
  """
  @spec workspaces_containing([Link.t()], term(), term()) :: [Link.t()]
  def workspaces_containing(links, point, os_path) when is_list(links) do
    target_point = comparison_point(point)
    target_path = comparison_path(os_path)

    links
    |> workspace_links()
    |> Enum.filter(&workspace_covers?(&1, links, target_point, target_path))
  end

  def workspaces_containing(_links, _point, _os_path), do: []

  defp workspace_covers?(%Link{members: members}, links, target_point, target_path) do
    members
    |> normal_members()
    |> Enum.any?(fn member ->
      member_point_match?(member, target_point) or
        member_path_match?(member, target_path) or
        member_resolves_to?(links, member, target_point)
    end)
  end

  defp normal_members(members) do
    {valid, _invalid} = member_refs(members)
    valid
  end

  defp member_point_match?(_member, nil), do: false
  defp member_point_match?(member, target_point), do: member["point"] == target_point

  defp member_path_match?(_member, nil), do: false

  defp member_path_match?(%{"path" => path}, target_path) when is_binary(path),
    do: comparison_form(path) == target_path

  defp member_path_match?(_member, _target_path), do: false

  defp member_resolves_to?(_links, _member, nil), do: false

  defp member_resolves_to?(links, member, target_point) do
    case member_link(links, member) do
      {:ok, %Link{point: point}} -> point == target_point
      _missing_or_nested -> false
    end
  end

  defp comparison_point(nil), do: nil
  defp comparison_point(%VctPath{} = point), do: VctPath.format(point)

  defp comparison_point(point) when is_binary(point) do
    case VctPath.parse(point) do
      {:ok, parsed} -> VctPath.format(parsed)
      {:error, _reason} -> nil
    end
  end

  defp comparison_point(_point), do: nil

  defp comparison_path(nil), do: nil

  defp comparison_path(os_path) when is_binary(os_path),
    do: comparison_form(normalize_os_path(os_path))

  defp comparison_path(_os_path), do: nil

  @doc """
  Sorts links by `last_opened_at` DESC, with `nil` timestamps LAST.
  """
  @spec sort_by_recency([Link.t()]) :: [Link.t()]
  def sort_by_recency(links) when is_list(links) do
    Enum.sort(links, fn
      %Link{last_opened_at: nil}, %Link{last_opened_at: nil} -> true
      %Link{last_opened_at: nil}, _other -> false
      _other, %Link{last_opened_at: nil} -> true
      a, b -> DateTime.compare(a.last_opened_at, b.last_opened_at) in [:gt, :eq]
    end)
  end

  @doc """
  Caps the PROJECT links at `cap` entries by EVICTING the oldest ones.

  RESERVED (system) links AND WORKSPACE links are always retained, and they do
  not count against the cap (a workspace is filtered exactly like a reserved
  link: it is simply not a project link). A `nil` `last_opened_at` counts as
  the oldest, and the sort is stable over the incoming list — which is the
  store's order (newest first, ties by point ascending) — so the outcome is
  deterministic. Surviving links keep their original list positions, so
  membership (not just count) is preserved.
  A non-positive or non-integer `cap` leaves the list untouched.
  """
  @spec enforce_cap([Link.t()], term()) :: [Link.t()]
  def enforce_cap(links, cap) when is_list(links) and is_integer(cap) and cap > 0 do
    project_count = links |> project_links() |> length()

    if project_count <= cap do
      links
    else
      kept_points =
        links
        |> project_links()
        |> sort_by_recency()
        |> Enum.take(cap)
        |> MapSet.new(& &1.point)

      Enum.filter(links, fn link ->
        not project_entry?(link) or MapSet.member?(kept_points, link.point)
      end)
    end
  end

  def enforce_cap(links, _cap), do: links

  ## Mutations

  @doc """
  Registers an OS path in the link table.

  Returns `{:ok, links, link}` — the updated list and the created/updated
  link. The rules, in order:

    1. the same normalized OS path already linked → refresh `last_opened_at`,
       update `name` only when a non-blank name is supplied, and KEEP the point —
       unless that point is RESERVED (a system link), in which case the row is
       re-pointed onto a fresh unique project point so the project becomes
       listable;
    2. a link with the same display name and point basename whose recorded OS
       path no longer exists → RE-POINT it (replace path/timestamp, keep the
       point stable);
    3. otherwise create a new link at a deduplicated
       `vct:///projects/<basename>[-N]` point.
  """
  @spec register([Link.t()], String.t(), String.t() | nil, DateTime.t() | nil) ::
          {:ok, [Link.t()], Link.t()}
  def register(links, os_path, name, now \\ nil)
      when is_list(links) and is_binary(os_path) do
    now = now || DateTime.utc_now()
    normalized = normalize_os_path(os_path)
    name = normalize_name(name)

    case find_by_os_path(links, normalized) do
      %Link{} = existing ->
        updated = %{
          existing
          | point: takeover_point(links, existing.point, normalized),
            path: normalized,
            name: name || existing.name,
            last_opened_at: now
        }

        {:ok, replace(links, existing, updated), updated}

      nil ->
        derived = name || display_name(normalized)
        base = path_basename(normalized)

        case repoint_candidate(links, derived, base) do
          %Link{} = target ->
            updated = %{target | path: normalized, name: derived, last_opened_at: now}
            {:ok, replace(links, target, updated), updated}

          nil ->
            point = unique_point(links, point_for_basename(base))
            link = Link.new(point, normalized, name: derived, last_opened_at: now)
            {:ok, links ++ [link], link}
        end
    end
  end

  # A link is re-pointable when it describes the same logical project (same
  # display name AND same point basename) but its recorded OS path is gone —
  # e.g. a link table written on another machine. Never requires the NEW path
  # to exist.
  defp repoint_candidate(links, derived, base) do
    Enum.find(links, fn link ->
      link.name == derived and
        VctPath.last_segment(link.point) == base and
        not File.exists?(link.path)
    end)
  end

  # A RESERVED (system) row is not a user's project: when a user OPENS the OS
  # path a system link happens to hold (e.g. the dev checkout behind
  # `vct:///genesis-source`), that row is RE-POINTED onto a fresh unique PROJECT
  # point so `EvoGit.VCT.projects/1` lists it. A non-reserved point never churns
  # under a stable path.
  defp takeover_point(links, point, normalized) do
    if reserved?(point) do
      unique_point(links, point_for_basename(path_basename(normalized)))
    else
      point
    end
  end

  @doc """
  Ensures `os_path` is linked at exactly `point` — the POINT-first rule used by
  reserved (system) links.

  PURE: no clock, no filesystem probe, no I/O. `last_opened_at` is never
  refreshed here (only `register/4` does that for a user "open"), so a repeated
  ensure never churns a timestamp. Returns
  `{:ok, links, link, changed?}` — or `{:error, reason}` for an unparseable
  point (`:invalid_point`) or a blank/non-binary OS path (`:invalid_path`).

  The rules, in order:

    1. `point` already holds the SAME normalized OS path → the existing link,
       unchanged (`changed? = false`): no rename, no timestamp churn;
    2. `point` already holds a DIFFERENT path → RE-POINT it (new path, the
       supplied name only when non-blank, point and `last_opened_at` kept); a
       row linking that same path at another point is removed, so an OS path
       never has two rows;
    3. no row at `point`, but the OS path is linked at another point → MOVE
       that row to `point` (path, name and `last_opened_at` preserved, the
       supplied name winning when non-blank);
    4. otherwise INSERT a new link at `point` with `last_opened_at: nil`
       (a system link is not "opened", so it sorts last among projects).

  Rule 3 is the DELIBERATE point-first override path (the caller names the point,
  so the point wins) — this function has NO no-steal guard. The boot-time
  `:system_links` merge is the one caller that adds one:
  `EvoGit.VCT.Links.merge_system_links/2` additionally refuses to move an OS path
  owned by a PROJECT link, so a host-declared system link can never carry a
  user's project row onto a reserved point (see `EvoGit.VCT.ensure_link/3`).

  Points stay unique: a row at `point` is never duplicated.

  A WORKSPACE point is refused with `{:error, :invalid_point}` — a workspace is
  created through `upsert_workspace/6`, never as a file link.
  """
  @spec ensure_link([Link.t()], VctPath.t() | String.t(), String.t(), String.t() | nil) ::
          {:ok, [Link.t()], Link.t(), boolean()} | {:error, link_error()}
  def ensure_link(links, point, os_path, name) when is_list(links) do
    with {:ok, canonical} <- VctPath.canonical(point),
         :ok <- reject_workspace_point(canonical),
         {:ok, normalized} <- ensure_os_path(os_path) do
      name = normalize_name(name)
      do_ensure_link(links, canonical, normalized, name)
    end
  end

  def ensure_link(_links, _point, _os_path, _name), do: {:error, :invalid_links}

  defp reject_workspace_point(point) do
    if workspace_point?(point), do: {:error, :invalid_point}, else: :ok
  end

  @doc """
  Creates or REPLACES the WORKSPACE link at `point` — the pure upsert rule
  behind `EvoGit.VCT.create_workspace/…`.

  Returns `{:ok, links, link}` (the updated list and the written workspace) or
  `{:error, :invalid_point}` for an unparseable/non-workspace point and the
  error of `EvoGit.VCT.Link.normalize_members/1` for invalid members.

  A row already at `point` is replaced IN PLACE (same list position), otherwise
  the workspace is appended. The written link is `kind: "workspace"`,
  `path: nil`, the supplied (normalized) name, the normalized members, the
  supplied description and `last_opened_at: now` (a `nil` `now` defaults to
  `DateTime.utc_now/0`, like `register/4`). The cap is NEVER applied here.
  """
  @spec upsert_workspace(
          [Link.t()],
          VctPath.t() | String.t(),
          String.t() | nil,
          [Link.member_ref()],
          String.t() | nil,
          DateTime.t() | nil
        ) :: {:ok, [Link.t()], Link.t()} | {:error, link_error() | Link.member_error()}
  def upsert_workspace(links, point, name, members, description, now \\ nil)

  def upsert_workspace(links, point, name, members, description, now)
      when is_list(links) do
    with {:ok, canonical} <- VctPath.canonical(point),
         :ok <- require_workspace_point(canonical),
         {:ok, normalized_members} <- Link.normalize_members(members) do
      link = %Link{
        point: canonical,
        path: nil,
        name: normalize_name(name),
        kind: "workspace",
        last_opened_at: now || DateTime.utc_now(),
        members: normalized_members,
        description: normalize_description(description)
      }

      case find_by_point(links, canonical) do
        %Link{} = existing -> {:ok, replace(links, existing, link), link}
        nil -> {:ok, links ++ [link], link}
      end
    end
  end

  def upsert_workspace(_links, _point, _name, _members, _description, _now),
    do: {:error, :invalid_links}

  defp require_workspace_point(point) do
    if workspace_point?(point), do: :ok, else: {:error, :invalid_point}
  end

  @doc false
  @spec put_workspace([Link.t()], Link.t()) :: [Link.t()]
  def put_workspace(links, %Link{point: point} = link) when is_list(links) do
    case find_by_point(links, point) do
      %Link{} = existing -> replace(links, existing, link)
      nil -> links ++ [link]
    end
  end

  def put_workspace(links, _link) when is_list(links), do: links

  defp do_ensure_link(links, point, normalized, name) do
    case find_by_point(links, point) do
      %Link{} = existing ->
        if comparison_form(existing.path) == comparison_form(normalized) do
          {:ok, links, existing, false}
        else
          updated = %{existing | path: normalized, name: name || existing.name}

          links =
            links
            |> drop_other_path_row(normalized, point)
            |> replace(existing, updated)

          {:ok, links, updated, true}
        end

      nil ->
        case find_by_os_path(links, normalized) do
          %Link{} = existing ->
            moved = %{existing | point: point, path: normalized, name: name || existing.name}
            {:ok, replace(links, existing, moved), moved, true}

          nil ->
            link =
              Link.new(point, normalized,
                name: name || display_name(normalized),
                last_opened_at: nil
              )

            {:ok, links ++ [link], link, true}
        end
    end
  end

  # One OS path, one row: a re-point must not leave the previous owner behind.
  defp drop_other_path_row(links, normalized, point) do
    case find_by_os_path(links, normalized) do
      %Link{point: ^point} -> links
      %Link{} = other -> List.delete(links, other)
      nil -> links
    end
  end

  defp ensure_os_path(path) when is_binary(path) do
    if String.trim(path) == "", do: {:error, :invalid_path}, else: {:ok, normalize_os_path(path)}
  end

  defp ensure_os_path(_path), do: {:error, :invalid_path}

  defp replace(links, old, new) do
    Enum.map(links, fn link -> if link.point == old.point, do: new, else: link end)
  end

  @doc """
  Removes the link at `point`. Returns `{:ok, links, removed_link}` or
  `{:error, :not_found}`.
  """
  @spec remove_by_point([Link.t()], String.t()) ::
          {:ok, [Link.t()], Link.t()} | {:error, :not_found}
  def remove_by_point(links, point) when is_list(links) and is_binary(point) do
    case find_by_point(links, point) do
      nil -> {:error, :not_found}
      link -> {:ok, List.delete(links, link), link}
    end
  end

  def remove_by_point(_links, _point), do: {:error, :not_found}

  @doc """
  Removes the link whose OS path is `os_path`. Returns `{:ok, links, link}`
  or `{:error, :not_found}`.
  """
  @spec remove_by_path([Link.t()], String.t()) ::
          {:ok, [Link.t()], Link.t()} | {:error, :not_found}
  def remove_by_path(links, os_path) when is_list(links) and is_binary(os_path) do
    case find_by_os_path(links, os_path) do
      nil -> {:error, :not_found}
      link -> {:ok, List.delete(links, link), link}
    end
  end

  def remove_by_path(_links, _os_path), do: {:error, :not_found}

  ## VCT path derivation

  @doc """
  Returns the canonical VCT URL for `relative_path` inside the link's point.

  `"./"`, `""` and `"."`-free relative paths map onto the link point itself;
  `"./src/auth"` and `"src/auth"` map onto `<point>/src/auth`. Returns `nil` for
  an absolute path, a `".."`/`"."` segment, a control-character segment or a
  non-binary input.

  Takes an already-resolved `%Link{}` plus a relative path — unlike
  `EvoGit.VCT.vct_path_for/2` and its batched companion
  `EvoGit.VCT.vct_paths_for/2`, which take a repo ROOT plus relative path(s) and
  resolve the containing link themselves (`EvoGit.VCT.Links.vct_paths/3` maps
  every path through this function after ONE link lookup).
  """
  @spec vct_path_for(Link.t(), term()) :: String.t() | nil
  def vct_path_for(%Link{point: point}, relative) when is_binary(relative) do
    with {:ok, parsed} <- VctPath.parse(point),
         {:ok, segments} <- relative_segments(relative) do
      safe_format(VctPath.join(parsed, segments))
    else
      _reason -> nil
    end
  end

  def vct_path_for(_link, _relative), do: nil

  defp relative_segments(relative) do
    relative
    |> String.trim()
    |> strip_leading_dot_slashes()
    |> build_segments()
  end

  defp build_segments(""), do: {:ok, []}

  defp build_segments(path) do
    cond do
      EvoGit.Platform.absolute_path?(path) ->
        {:error, :absolute}

      true ->
        segments = path |> String.replace("\\", "/") |> String.split("/", trim: true)

        if Enum.any?(segments, &(&1 in [".", ".."])) do
          {:error, :invalid_segment}
        else
          {:ok, segments}
        end
    end
  end

  defp strip_leading_dot_slashes("./" <> rest), do: strip_leading_dot_slashes(rest)
  defp strip_leading_dot_slashes(".\\" <> rest), do: strip_leading_dot_slashes(rest)
  defp strip_leading_dot_slashes(path), do: path

  defp safe_format(path) do
    VctPath.format(path)
  rescue
    # `VctPath.format/1` validates its segments and RAISES on garbage; this is a
    # best-effort display formatter over possibly-unparseable stored points, so
    # a raise there must answer `nil` instead of killing the caller's table read.
    ArgumentError -> nil
  end

  ## Points

  @doc """
  Turns arbitrary text into a VALID VCT path segment: folds `/` and `\\` to
  `-`, strips control characters, trims the result, and maps `""`, `"."` and
  `".."` to `"project"`.

  It is a SANITIZER, not a slugifier: no downcasing, no transliteration, no
  space collapsing.
  """
  @spec point_segment(term()) :: String.t()
  def point_segment(raw) do
    segment =
      raw
      |> to_string()
      |> String.replace(~r{[/\\]}, "-")
      |> String.replace(~r/[\x00-\x1F\x7F]/, "")
      |> String.trim()

    if segment in ["", ".", ".."], do: "project", else: segment
  end

  @doc """
  Returns the first unused `vct:///projects/<segment>[-N]` point.
  """
  @spec unique_point([Link.t()], String.t()) :: String.t()
  def unique_point(links, base) when is_list(links) and is_binary(base),
    do: unique_point(links, base, 1)

  defp unique_point(links, base, counter) do
    candidate = if counter == 1, do: base, else: base <> "-" <> Integer.to_string(counter)

    if find_by_point(links, candidate) do
      unique_point(links, base, counter + 1)
    else
      candidate
    end
  end

  defp point_for_basename(basename) do
    VctPath.format(VctPath.join(@projects_prefix, point_segment(basename)))
  end
end
