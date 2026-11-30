defmodule EvoGit.VCT.Link do
  @moduledoc """
  A link entry of the Virtual Context Tree (VCT).

  A link binds a canonical VCT point (`vct:///projects/foo`) to an absolute OS
  path on the local host. A link is still metadata and its OS path need not
  exist, but `EvoGit.VCT` materializes it under the VCT root as a symlink
  (project/reserved) or a real directory of member symlinks (workspace).

  `kind` is a plain string so later iterations can add link kinds. Two kinds
  exist today:

    * `"git"` — a PROJECT (or reserved/system) link: it owns ONE absolute OS
      path and that path is required.
    * `"workspace"` — a pure GROUPING point below `vct:///workspaces/<slug>`. A
      workspace has **no OS path at all** (`path: nil`: no directory, no
      worktree, no file view) and instead carries an ORDERED `members` list plus
      an optional `description`.

  A member ref (`t:member_ref/0`) is a STRING-KEYED map carrying ALL FOUR keys
  `"id"`, `"role"` (`"primary"` or `"member"`), `"point"` and `"path"`, with at
  least one of the latter two non-nil; order is significant and a member's
  target need not exist. The `"id"` is the member repository's directory name
  (sanitized, deduped inside one workspace) and is STABLE for the life of the
  membership; the first member is the `"primary"` one. A member point is never
  itself a workspace point — nesting is refused when the workspace is created,
  so a workspace tree is exactly ONE level deep and cycles are structurally
  impossible.
  """

  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table

  defstruct [
    :point,
    :path,
    :name,
    kind: "git",
    last_opened_at: nil,
    members: [],
    description: nil
  ]

  @typedoc """
  A workspace member ref: a STRING-KEYED map with `"id"`, `"role"`, `"point"`
  and `"path"` (all four keys present after normalization, at least one of
  `"point"`/`"path"` non-nil).

  `"id"` is a stable, filesystem-safe member id; `"role"` is exactly
  `"primary"` or `"member"`. Order is significant and a member's target need
  not exist.
  """
  @type member_ref :: %{String.t() => String.t() | nil}

  # The alias exists only because `EvoGit.VCT.workspace_resolution/0`
  # (`../vct.ex`, outside this package's write scope) references `member()`.
  @type member :: member_ref()

  @typedoc """
  A workspace-member normalization failure.

  The reasons the member validators actually return: `{:invalid_member, ref}` (a
  non-map, neither key usable, a non-binary/unparseable point, a
  blank/relative/non-binary path, both keys nil) from `member/1`'s helpers, and
  `{:member_is_workspace, point}` (workspaces never nest) from
  `decode_member_point/2`. `:invalid_members` is contributed only by the
  LIST-level validator `normalize_members/1` for a non-list.
  """
  @type member_error ::
          {:invalid_member, term()} | {:member_is_workspace, String.t()} | :invalid_members

  @typedoc """
  A `from_map/1` failure reason — the LENIENT loader's real union.

  `:invalid_link` for a non-map, `EvoGit.VCT.Path.parse_error/0` for an
  unparseable persisted point (propagated by `decode_point/1`), and the shape
  failures `:invalid_point` (point absent/non-binary), `:invalid_path` (a
  present, blank or non-binary path) and `:invalid_members` (members present but
  not a list).
  """
  @type decode_error ::
          VctPath.parse_error() | :invalid_point | :invalid_path | :invalid_members

  @type t :: %__MODULE__{
          point: String.t(),
          path: String.t() | nil,
          name: String.t(),
          kind: String.t(),
          last_opened_at: DateTime.t() | nil,
          members: [member_ref()],
          description: String.t() | nil
        }

  @type new_opt ::
          {:name, String.t()}
          | {:kind, String.t()}
          | {:last_opened_at, DateTime.t() | nil}
          | {:members, [member_ref()]}
          | {:description, String.t() | nil}

  @git_kind "git"
  @workspace_kind "workspace"

  @atom_keys %{
    "id" => :id,
    "role" => :role,
    "point" => :point,
    "path" => :path,
    "name" => :name,
    "kind" => :kind,
    "last_opened_at" => :last_opened_at,
    "members" => :members,
    "description" => :description
  }

  @doc """
  Builds a link, validating its VCT point and canonicalizing it.

  ## Options

    * `:name` — display name (default: `Path.basename/1` of `path`, or the
      workspace point's slug for a workspace)
    * `:kind` — link kind (default: `"git"`)
    * `:last_opened_at` — a `DateTime` or `nil` (default: `DateTime.utc_now/0`)
    * `:members` — workspace members (default: `[]`), normalized through
      `normalize_members/1`
    * `:description` — workspace description (default: `nil`)

  Raises `ArgumentError` when the point is invalid, when a `"git"` link's
  `path` is not a non-empty binary, when a `"workspace"` link carries a path,
  and when a workspace point is used for a non-workspace link.
  """
  @spec new(VctPath.t() | String.t(), String.t() | nil, [new_opt()]) :: t()
  def new(point, path, opts \\ []) do
    point = VctPath.canonical!(point)

    case normalize_kind(Keyword.get(opts, :kind, @git_kind)) do
      @workspace_kind -> new_workspace(point, path, opts)
      kind -> new_file_link(point, path, kind, opts)
    end
  end

  defp new_workspace(point, path, opts) do
    unless is_nil(path) do
      raise ArgumentError,
            "invalid VCT workspace path: #{inspect(path)} " <>
              "(a workspace link has no OS path — pass nil)"
    end

    unless Table.workspace_point?(point) do
      raise ArgumentError,
            "invalid VCT workspace point: #{inspect(point)} " <>
              "(a workspace link point must be vct:///workspaces/<name>)"
    end

    %__MODULE__{
      point: point,
      path: nil,
      name: Keyword.get(opts, :name) || VctPath.last_segment(point),
      kind: @workspace_kind,
      last_opened_at: Keyword.get(opts, :last_opened_at, DateTime.utc_now()),
      members: validate_members!(Keyword.get(opts, :members, [])),
      description: Table.normalize_description(Keyword.get(opts, :description))
    }
  end

  defp new_file_link(point, path, kind, opts) do
    if Table.workspace_point?(point) do
      raise ArgumentError,
            "invalid VCT link point: #{inspect(point)} " <>
              "(a workspace point is never a file link — use kind: \"workspace\" with a nil path)"
    end

    path = validate_path!(path)

    %__MODULE__{
      point: point,
      path: path,
      name: Keyword.get(opts, :name) || Path.basename(path),
      kind: kind,
      last_opened_at: Keyword.get(opts, :last_opened_at, DateTime.utc_now())
    }
  end

  @doc """
  Normalizes ONE workspace member ref (an atom- OR string-keyed map).

  Returns `{:ok, member_ref()}` — a STRING-keyed map carrying BOTH keys, so it
  is always re-encodable (`%{"point" => nil | canonical point, "path" => nil |
  normalized_os_path}`) — or one of:

    * `{:error, {:invalid_member, ref}}` — not a map, neither key present, a
      non-binary point, an unparseable point, or a blank/relative/non-binary
      path;
    * `{:error, {:member_is_workspace, point}}` — the point is a workspace
      point (workspaces never nest).

  Nothing is required to exist: a member may name an unlinked path or a link
  whose OS path is missing.
  """
  @spec member(term()) ::
          {:ok, member_ref()}
          | {:error, {:invalid_member, term()} | {:member_is_workspace, String.t()}}
  def member(ref) when is_map(ref) do
    with {:ok, point} <- member_point(ref),
         {:ok, path} <- member_path(ref) do
      if is_nil(point) and is_nil(path) do
        {:error, {:invalid_member, ref}}
      else
        {:ok, %{"point" => point, "path" => path}}
      end
    end
  end

  def member(ref), do: {:error, {:invalid_member, ref}}

  @doc """
  Normalizes an ORDERED list of workspace member refs — the STRICT creation
  validator.

  Returns `{:ok, members}` (order preserved) with every entry carrying ALL FOUR
  keys `%{"id", "role", "point", "path"}`: each ref is validated with
  `member/1`, the role is assigned by POSITION (index 0 is `"primary"`, the
  rest `"member"`) and the id is minted from the member repository's directory
  name (the ref's `path` basename, else the point's last segment), sanitized and
  suffixed `-2`, `-3`, … on collision INSIDE this workspace. Returns
  `{:error, :invalid_members}` for a non-list, or the error of the first
  invalid member (see `member/1`).

  Use this on the CREATION path (`new/3`), where a bad ref is a caller mistake
  worth refusing (an unparseable point, a workspace point, a relative path).
  LOADING a persisted row must never use it: see `from_map/1`.
  """
  @spec normalize_members(term()) :: {:ok, [member_ref()]} | {:error, member_error()}
  def normalize_members(members) when is_list(members) do
    members
    |> normalize_each()
    |> case do
      {:ok, refs} -> {:ok, mint_member_refs(refs)}
      {:error, reason} -> {:error, reason}
    end
  end

  def normalize_members(_members), do: {:error, :invalid_members}

  defp normalize_each(members) do
    members
    |> Enum.reduce_while({:ok, []}, fn ref, {:ok, acc} ->
      case member(ref) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Assigns role by position and mints ids in STORED order, so a collision is
  # suffixed deterministically (`-2`, `-3`, …).
  defp mint_member_refs(refs) do
    {minted, _seen} =
      refs
      |> Enum.with_index()
      |> Enum.map_reduce(MapSet.new(), fn {ref, index}, seen ->
        {id, seen} = dedupe_member_id(sanitize_member_id(creation_member_base(ref)), seen)
        role = if index == 0, do: "primary", else: "member"

        {%{"id" => id, "role" => role, "point" => ref["point"], "path" => ref["path"]}, seen}
      end)

    minted
  end

  # CREATION derivation: the ref's own `path` basename when present, else the
  # point's last segment.
  defp creation_member_base(ref) do
    case ref["path"] do
      path when is_binary(path) and path != "" -> Table.path_basename(path)
      _missing -> point_segment(ref["point"])
    end
  end

  defp point_segment(point) when is_binary(point) do
    case VctPath.parse(point) do
      {:ok, %VctPath{segments: segments}} -> List.last(segments)
      {:error, _reason} -> nil
    end
  end

  defp point_segment(_point), do: nil

  @doc false
  @spec sanitize_member_id(term()) :: String.t()
  def sanitize_member_id(raw) do
    id =
      raw
      |> id_source()
      |> String.replace(~r{[/\\]}, "-")
      |> String.replace(~r/[\x00-\x1F\x7F]/, "")
      |> String.trim()

    if id in ["", ".", ".."], do: "member", else: id
  end

  defp id_source(raw) when is_binary(raw), do: raw
  defp id_source(raw) when is_atom(raw) and not is_nil(raw), do: Atom.to_string(raw)
  defp id_source(_raw), do: ""

  @doc false
  @spec dedupe_member_id(String.t(), MapSet.t()) :: {String.t(), MapSet.t()}
  def dedupe_member_id(base, seen) when is_binary(base) and is_struct(seen, MapSet) do
    dedupe_member_id(base, seen, 1)
  end

  def dedupe_member_id(base, _seen),
    do: dedupe_member_id(sanitize_member_id(base), MapSet.new(), 1)

  defp dedupe_member_id(base, seen, counter) do
    candidate = if counter == 1, do: base, else: base <> "-" <> Integer.to_string(counter)

    if MapSet.member?(seen, candidate) do
      dedupe_member_id(base, seen, counter + 1)
    else
      {candidate, MapSet.put(seen, candidate)}
    end
  end

  @doc false
  @spec slug(t()) :: String.t() | nil
  def slug(%__MODULE__{point: point} = link) do
    if workspace?(link), do: VctPath.last_segment(point), else: nil
  end

  def slug(_link), do: nil

  @doc """
  Returns `true` when `link` is a WORKSPACE link.

  The POINT is the identity: this is the link-shaped spelling of
  `EvoGit.VCT.Table.workspace_point?/1`, the ONE predicate that decides what a
  workspace is. The `kind` field is only a storage-class label (shared by
  project and reserved links) and never expresses the
  project/workspace/reserved split.

  TOTAL: a non-link input, and a link whose `point` is not a workspace point
  (`nil`, a project point, a reserved point), is `false` — never a raise.
  """
  @spec workspace?(term()) :: boolean()
  def workspace?(%__MODULE__{point: point}), do: Table.workspace_point?(point)
  def workspace?(_link), do: false

  @doc """
  Decodes a link from a persisted (JSON) map. LENIENT by contract: loading
  never loses a stored row.

  Accepts string-keyed maps (JSON) as well as atom-keyed ones. Returns
  `{:ok, link}`, or `{:error, reason}` when the map is not a map, the point is
  missing/invalid (the reason of `EvoGit.VCT.Path.parse/1` is propagated), the
  path is present but not a non-empty binary, or `members` is present but is not
  a list (`{:error, :invalid_members}`).

  A workspace row decodes with `path: nil` (an absent or `nil` `path` is
  accepted; `members` absent/`nil` decodes to `[]`; `description` is a string or
  `nil`). `members` must already be decoded — a JSON BINARY is not accepted at
  this boundary (the store layer decodes it).

  Members are preserved AS STORED: each map element (string- OR atom-keyed)
  decodes to `%{"id", "role", "point", "path"}` (all four keys; absent values are
  `nil`) WITHOUT being parsed, canonicalized, validated or re-minted, and a
  non-map element is dropped. `"id"`/`"role"` therefore round-trip a persisted
  workspace exactly (a legacy row keeps `nil` there until resolution derives
  them). That is deliberately NOT `normalize_members/1` (the strict creation
  validator): a hand-written, legacy or corrupted row may carry a
  workspace-point member or an unusable ref, and it must still load so
  RESOLUTION can diagnose it — an unusable ref is reported `missing` and a
  workspace ref `nested` by `EvoGit.VCT.workspace_members/1`. Refusing it here
  would drop the whole workspace row instead.

  An absent, `nil` or unparseable ISO-8601 `last_opened_at` decodes to `nil`
  without raising.
  """
  # TOTAL: the non-map clause answers `{:error, :invalid_link}`, so the input is
  # `term()` rather than `map()`.
  @spec from_map(term()) :: {:ok, t()} | {:error, decode_error() | :invalid_link}
  def from_map(map) when is_map(map) do
    with {:ok, point} <- decode_point(map),
         {:ok, path} <- decode_path(map),
         {:ok, members} <- decode_members(map) do
      {:ok,
       %__MODULE__{
         point: point,
         path: path,
         name: decode_string(map, "name") || default_name(point, path),
         kind: decode_string(map, "kind") || @git_kind,
         last_opened_at: decode_datetime(map),
         members: members,
         description: decode_string(map, "description")
       }}
    end
  end

  def from_map(_other), do: {:error, :invalid_link}

  @doc """
  Encodes a link as a STRING-keyed map suitable for JSON.

  Always carries `"point"`, `"path"`, `"name"`, `"kind"`, `"last_opened_at"`
  (ISO-8601 or `nil`), `"members"` (a list of member maps) and `"description"`
  — `"path"` is `nil` for a workspace.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = link) do
    %{
      "point" => link.point,
      "path" => link.path,
      "name" => link.name,
      "kind" => link.kind,
      "last_opened_at" => encode_datetime(link.last_opened_at),
      "members" => encode_members(link.members),
      "description" => link.description
    }
  end

  ## Member normalization helpers

  defp member_point(ref) do
    case fetch(ref, "point") do
      nil -> {:ok, nil}
      %VctPath{} = point -> decode_member_point(VctPath.format(point), ref)
      point when is_binary(point) -> decode_member_point(point, ref)
      _other -> {:error, {:invalid_member, ref}}
    end
  end

  defp decode_member_point(point, ref) do
    case VctPath.parse(point) do
      {:ok, parsed} ->
        canonical = VctPath.format(parsed)

        if Table.workspace_point?(canonical) do
          {:error, {:member_is_workspace, canonical}}
        else
          {:ok, canonical}
        end

      {:error, _reason} ->
        {:error, {:invalid_member, ref}}
    end
  end

  defp member_path(ref) do
    case fetch(ref, "path") do
      nil ->
        {:ok, nil}

      path when is_binary(path) ->
        trimmed = String.trim(path)

        if trimmed != "" and EvoGit.Platform.absolute_path?(trimmed) do
          {:ok, Table.normalize_os_path(trimmed)}
        else
          {:error, {:invalid_member, ref}}
        end

      _other ->
        {:error, {:invalid_member, ref}}
    end
  end

  defp validate_members!(members) do
    case normalize_members(members) do
      {:ok, normalized} -> normalized
      {:error, reason} -> raise ArgumentError, members_error(reason)
    end
  end

  defp members_error(:invalid_members) do
    "invalid VCT workspace members: expected a list of member maps " <>
      "(%{point: …, path: …} or %{\"point\" => …, \"path\" => …})"
  end

  defp members_error({:member_is_workspace, point}) do
    "invalid VCT workspace member: #{inspect(point)} is a workspace " <>
      "(workspaces never nest)"
  end

  defp members_error({:invalid_member, ref}) do
    "invalid VCT workspace member: #{inspect(ref)} " <>
      "(each member needs at least one of a valid vct:/// point or an absolute OS path)"
  end

  defp members_error(reason), do: "invalid VCT workspace members: #{inspect(reason)}"

  ## Decoding helpers

  defp decode_point(map) do
    case fetch(map, "point") do
      point when is_binary(point) ->
        case VctPath.parse(point) do
          {:ok, parsed} -> {:ok, VctPath.format(parsed)}
          {:error, reason} -> {:error, reason}
        end

      _missing ->
        {:error, :invalid_point}
    end
  end

  # A workspace has no OS path, so an absent/`nil` path is `nil`; a present
  # value must still be a non-empty binary (unchanged for file links).
  defp decode_path(map) do
    case fetch(map, "path") do
      nil -> {:ok, nil}
      path when is_binary(path) and path != "" -> {:ok, path}
      _missing -> {:error, :invalid_path}
    end
  end

  # LENIENT, by contrast with `normalize_members/1`: a persisted row is data we
  # must LOAD, not a creation request we may refuse. Routing this through the
  # strict validator would reject a hand-written/legacy/corrupted row (a
  # workspace-point member, an unusable ref) and make
  # `EvoGit.VCT.load_links/1` drop the whole workspace, so
  # `EvoGit.VCT.workspace_members/1` could never report `:nested` / `:missing`
  # for real stored data. Resolution owns that diagnosis; decoding only
  # normalizes the map SHAPE (STRING keys, both keys present, string-or-nil) and
  # keeps every value verbatim.
  defp decode_members(map) do
    case fetch(map, "members") do
      nil -> {:ok, []}
      members when is_list(members) -> {:ok, stored_members(members)}
      _other -> {:error, :invalid_members}
    end
  end

  # Keeps the stored refs ORDER and their values verbatim (no id re-minting, no
  # point parsing, no path absolutizing), dropping only an element that is not a
  # map at all. ALL FOUR keys are always emitted, so a legacy row without
  # `"id"`/`"role"` loads with `nil` there and resolution derives them.
  defp stored_members(members) do
    members
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn ref ->
      %{
        "id" => string_or_nil(fetch_member(ref, "id")),
        "role" => string_or_nil(fetch_member(ref, "role")),
        "point" => string_or_nil(fetch_member(ref, "point")),
        "path" => string_or_nil(fetch_member(ref, "path"))
      }
    end)
  end

  defp default_name(_point, path) when is_binary(path) and path != "", do: Path.basename(path)

  defp default_name(point, _path), do: VctPath.last_segment(point) || ""

  defp decode_string(map, key) do
    case fetch(map, key) do
      value when is_binary(value) -> value
      _missing -> nil
    end
  end

  defp decode_datetime(map) do
    case fetch(map, "last_opened_at") do
      %DateTime{} = datetime ->
        datetime

      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, _offset} -> datetime
          {:error, _reason} -> nil
        end

      _missing ->
        nil
    end
  end

  # TOTAL: a key with no atom spelling in `@atom_keys` reads as `nil` instead of
  # raising, so a stored row carrying an unknown column never breaks a load.
  defp fetch(map, key) when is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        case Map.fetch(@atom_keys, key) do
          {:ok, atom} -> Map.get(map, atom)
          :error -> nil
        end
    end
  end

  ## Encoding helpers

  defp encode_datetime(nil), do: nil
  defp encode_datetime(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)

  defp encode_members(members) when is_list(members), do: Enum.map(members, &encode_member/1)
  defp encode_members(_members), do: []

  # EVERY key round-trips: `member/1` canonicalizes `point`/`path`, while
  # `"id"`/`"role"` are persisted verbatim (they are meaningless to `member/1`,
  # which is why it must never be used to rebuild the map).
  defp encode_member(ref) do
    {point, path} =
      case member(ref) do
        {:ok, %{"point" => point, "path" => path}} ->
          {point, path}

        {:error, _reason} ->
          # A hand-built struct may carry an un-normalized member; keep the
          # encode TOTAL and JSON-safe instead of raising (the link layer never
          # writes such a value — `new/3` and `from_map/1` normalize).
          {string_or_nil(fetch_member(ref, "point")), string_or_nil(fetch_member(ref, "path"))}
      end

    %{
      "id" => string_or_nil(fetch_member(ref, "id")),
      "role" => string_or_nil(fetch_member(ref, "role")),
      "point" => point,
      "path" => path
    }
  end

  # TOTAL, like `fetch/2`: an absent key in either spelling is `nil`, never a
  # raise — a legacy member ref carries only `"point"`/`"path"`.
  defp fetch_member(ref, key) when is_map(ref) do
    case Map.fetch(ref, key) do
      {:ok, value} ->
        value

      :error ->
        case Map.fetch(@atom_keys, key) do
          {:ok, atom} -> Map.get(ref, atom)
          :error -> nil
        end
    end
  end

  defp fetch_member(_ref, _key), do: nil

  # The ONE contract of this decode helper: a binary passes through VERBATIM
  # (including `""`), every other value becomes `nil`. It is never validation —
  # `member/1` and `normalize_members/1` own that.
  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  ## Validation

  defp normalize_kind(kind) when is_binary(kind), do: kind
  defp normalize_kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp normalize_kind(kind), do: kind

  defp validate_path!(path) when is_binary(path) and path != "", do: path

  defp validate_path!(path) do
    raise ArgumentError,
          "invalid VCT link path: #{inspect(path)} (must be a non-empty absolute path string)"
  end
end
