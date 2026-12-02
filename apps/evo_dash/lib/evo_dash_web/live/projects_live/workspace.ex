defmodule EvoDashWeb.ProjectsLive.Workspace do
  @moduledoc """
  PURE workspace helpers for the `EvoDashWeb.ProjectsLive` surfaces.

  Under the phase-2 model (`docs/workspace-model.md`) a PROJECT **IS** a
  workspace: one `slug` (the point's last segment, changed only through the
  core's `change_workspace_slug`), one editable display `name`, an optional
  `description` and an ORDERED member list of real git repositories (the first
  member carries `role: "primary"`). The workspace entry the page holds is the
  core's flat `t:EvoGit.VCT.workspace_entry/0` map:

      %{
        slug: String.t(),
        name: String.t(),
        description: String.t() | nil,
        point: String.t(),
        path: String.t() | nil,
        members: [%{id: String.t(), role: String.t(), name: String.t() | nil,
                    path: String.t() | nil, point: String.t() | nil}],
        missing: [map()],
        nested: [map()]
      }

  This module performs NO I/O: it only reads the already-loaded entries, derives
  the display facts and maps a core refusal to its user-facing line. Resolving,
  linking and mutating live in `EvoDashWeb.ProjectsLive.WorkspaceEdit`.
  """

  use Gettext, backend: EvoDashWeb.Gettext

  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.ProjectFlow

  @whitespace ~r/\s/
  @control_chars ~r/[\x00-\x1F\x7F]/

  @doc """
  The loaded workspace entry whose point is `point`, or nil.
  """
  @spec entry([map()] | term(), term()) :: map() | nil
  def entry(entries, point) when is_list(entries) and is_binary(point) do
    Enum.find(entries, fn
      %{} = candidate -> field(candidate, :point) == point
      _ -> false
    end)
  end

  def entry(_entries, _point), do: nil

  @doc """
  The loaded workspace entry for the page's current selection
  (`assigns[:active_project_path]`), or nil.
  """
  @spec selected(map()) :: map() | nil
  def selected(assigns) when is_map(assigns) do
    entry(Map.get(assigns, :projects) || [], Map.get(assigns, :active_project_path))
  end

  def selected(_assigns), do: nil

  @doc """
  The workspace's primary member (the first `role: "primary"`, else the first
  member), or nil when it has none.
  """
  @spec primary_member(map() | nil) :: map() | nil
  def primary_member(entry) do
    members = members(entry)

    Enum.find(members, &(field(&1, :role) == "primary")) || List.first(members)
  end

  @doc """
  The absolute OS path of the workspace's primary member, or nil.
  """
  @spec primary_path(map() | nil) :: String.t() | nil
  def primary_path(entry), do: member_path(primary_member(entry))

  @doc """
  The workspace's members that resolve to a real repository path (a member with
  no OS path is an unresolved ref and is reported through `missing_refs/1`).
  """
  @spec resolved_members(map() | nil) :: [map()]
  def resolved_members(entry), do: Enum.filter(members(entry), &(member_path(&1) != nil))

  @doc """
  True when a workspace selection cannot launch a task: a workspace-shaped entry
  whose `members` hold no member with a resolved (binary, non-empty) `path`.

  An entry is workspace-shaped when it is a map carrying a `members` key
  (atom- or string-keyed) and is not a git-link-shaped entry
  (`kind: "git"`). Everything else — `nil`, a non-map, a plain project map
  without `members`, a `%EvoGit.VCT.Link{kind: "git"}` — is NOT blocked, so a
  non-workspace selection keeps its own gating.
  """
  @spec launch_blocked?(term()) :: boolean()
  def launch_blocked?(entry) when is_map(entry) do
    workspace_shaped?(entry) and resolved_members(entry) == []
  end

  def launch_blocked?(_entry), do: false

  defp workspace_shaped?(entry) do
    field(entry, :kind) != "git" and
      (Map.has_key?(entry, :members) or Map.has_key?(entry, "members"))
  end

  @doc """
  The entry's stored refs that resolve to nothing (`missing`), tolerant of the
  atom/string key shape.
  """
  @spec missing(map() | nil) :: [term()]
  def missing(entry), do: list(field(entry, :missing))

  @doc """
  The entry's stored refs that name another workspace (`nested`), tolerant of
  the atom/string key shape.
  """
  @spec nested(map() | nil) :: [term()]
  def nested(entry), do: list(field(entry, :nested))

  @doc """
  The stored refs that resolve to nothing (`missing`) or name another workspace
  (`nested`), rendered as text, deduped, blanks dropped.
  """
  @spec missing_refs(map() | nil) :: [String.t()]
  def missing_refs(entry) do
    refs = missing(entry) ++ nested(entry)

    refs
    |> Enum.map(&ref_text/1)
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
  end

  @doc """
  The resolved members' display labels (`name`, else `id`, else `point`).
  """
  @spec member_names(map() | nil) :: [String.t()]
  def member_names(entry) do
    entry
    |> resolved_members()
    |> Enum.map(&member_label/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  The workspace's description, or nil when absent/blank.
  """
  @spec description(map() | nil) :: String.t() | nil
  def description(entry), do: blank_to_nil(field(entry, :description))

  @doc """
  The one-line secondary label under the workspace name: the description when
  present, else the member names joined with " · ", else nil.
  """
  @spec secondary_line(map() | nil) :: String.t() | nil
  def secondary_line(entry) do
    description(entry) ||
      case member_names(entry) do
        [] -> nil
        names -> Enum.join(names, " · ")
      end
  end

  @doc """
  The workspace's display name: the entry's `name` when present, else the point's
  slug (never an empty string for a usable point).
  """
  @spec display_name(map() | nil, term()) :: String.t()
  def display_name(entry, point) do
    case blank_to_nil(field(entry, :name)) do
      nil -> slug(point) || ""
      name -> name
    end
  end

  @doc """
  The point's LAST SEGMENT — the workspace slug.

  TOTAL over any input: an entry map (atom- or string-keyed) answers the slug of
  its own `point`, a bare point binary its last segment, and nil / non-binary /
  blank answers nil. No sanitizing: a value that is not a valid slug
  (`valid_slug?/1`) is reported as the raw segment so the caller can refuse it.
  """
  @spec slug(term()) :: String.t() | nil
  def slug(entry) when is_map(entry), do: slug(field(entry, :point))

  def slug(point) when is_binary(point) do
    point
    |> String.split("/", trim: false)
    |> List.last()
    |> blank_to_nil()
  end

  def slug(_point), do: nil

  @doc """
  True only for ONE canonical VCT segment, mirroring the core's
  `EvoGit.VCT.Table.point_segment/1` + `EvoGit.VctPath.valid_segment?/1` rules:
  a non-blank binary that is already trimmed, carries no `/` or `\\`, has no
  whitespace, is not `.`/`..` and holds no control characters.
  """
  @spec valid_slug?(term()) :: boolean()
  def valid_slug?(slug) when is_binary(slug) do
    String.trim(slug) != "" and
      String.trim(slug) == slug and
      not String.contains?(slug, ["/", "\\"]) and
      not Regex.match?(@whitespace, slug) and
      slug not in [".", ".."] and
      not Regex.match?(@control_chars, slug)
  end

  def valid_slug?(_slug), do: false

  @doc """
  The member ids in STORED order (blanks dropped).
  """
  @spec ordered_member_ids(map() | nil) :: [String.t()]
  def ordered_member_ids(entry) do
    entry
    |> members()
    |> Enum.map(&member_id/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Moves `id` one step in `"up"`/`"down"` direction, clamped at the ends; an
  unknown id or a non-list leaves the order unchanged.
  """
  @spec move([String.t()], term(), term()) :: [String.t()]
  def move(ids, id, direction) when is_list(ids) and direction in ["up", "down"] do
    case Enum.find_index(ids, &(&1 == id)) do
      nil ->
        ids

      index ->
        target = if direction == "up", do: index - 1, else: index + 1

        if target < 0 or target >= length(ids) do
          ids
        else
          swap(ids, index, target)
        end
    end
  end

  def move(ids, _id, _direction), do: ids

  @doc """
  Classifies a user-typed workspace member value.

    * a trimmed absolute OS path for `node` → `{:ok, %{"path" => value}}`;
    * a project point (`vct:///projects/…`) → `{:ok, %{"point" => value}}`;
    * any workspace point (`vct:///workspaces/…`) → `{:error, :member_is_workspace}`
      (workspaces never nest);
    * anything else → `{:error, :invalid_member}`.
  """
  @spec member_ref(term(), node()) ::
          {:ok, %{String.t() => String.t()}} | {:error, :invalid_member | :member_is_workspace}
  def member_ref(value, node) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        {:error, :invalid_member}

      DraftScope.workspace_point?(trimmed) ->
        {:error, :member_is_workspace}

      DraftScope.point?(trimmed) ->
        {:ok, %{"point" => trimmed}}

      ProjectFlow.absolute_path_for_node?(node, trimmed) ->
        {:ok, %{"path" => trimmed}}

      true ->
        {:error, :invalid_member}
    end
  end

  def member_ref(_value, _node), do: {:error, :invalid_member}

  @doc """
  Renders a workspace member ref: a binary passes through, a map yields its
  `point` else its `path`, anything else is inspected.
  """
  @spec ref_text(term()) :: String.t()
  def ref_text(ref) when is_binary(ref), do: ref

  def ref_text(ref) when is_map(ref) do
    point = Map.get(ref, "point") || Map.get(ref, :point)
    path = Map.get(ref, "path") || Map.get(ref, :path)

    cond do
      is_binary(point) -> point
      is_binary(path) -> path
      true -> inspect(ref)
    end
  end

  def ref_text(ref), do: inspect(ref)

  @doc """
  Maps a workspace registry error to its user-facing flash line.
  """
  @spec error_message(term()) :: String.t()
  def error_message(:not_found),
    do: gettext("This workspace no longer exists.")

  def error_message(:repository_not_found),
    do: gettext("That repository folder does not exist.")

  def error_message(:invalid_member),
    do: gettext("Invalid repository.")

  def error_message(:member_is_workspace),
    do: gettext("A workspace cannot contain another workspace.")

  def error_message(:not_a_workspace),
    do: gettext("That VCT point is not a workspace.")

  def error_message(:invalid_point),
    do: gettext("This workspace has an invalid VCT point.")

  def error_message(:invalid_name),
    do: gettext("Enter a workspace name.")

  # zh_CN: slug 就是 VCT 点的最后一段（唯一的一段）：不能含 `/`、`\`、空白，
  # 不能只是 `.`/`..`，也不能带控制字符。
  def error_message(:invalid_slug),
    do: gettext("Enter a slug of one path segment: no `/` or `\\`, no spaces, not just dots.")

  # zh_CN: 该 slug 已被另一个工作区（项目）占用。
  def error_message(:slug_taken),
    do: gettext("That slug is already in use.")

  # zh_CN: 该 VCT 点属于保留链接（如 genesis-source），不能使用。
  def error_message(:reserved_point),
    do: gettext("That VCT point is reserved.")

  # zh_CN: 工作区存储（SQLite store）暂时不可用。
  def error_message(:store_unavailable),
    do: gettext("The workspace store is unavailable. Please try again.")

  def error_message(:no_members),
    do: gettext("Add at least one repository to this workspace.")

  def error_message(:invalid_members),
    do: gettext("The workspace's repositories are invalid.")

  def error_message(:invalid_member_order),
    do: gettext("The workspace's repository order is invalid.")

  def error_message(:member_exists),
    do: gettext("That repository is already part of this workspace.")

  def error_message(:member_not_found),
    do: gettext("That repository is not part of this workspace.")

  def error_message(:last_member),
    do: gettext("A workspace needs at least one repository.")

  def error_message({:member_is_workspace, ref}),
    do:
      gettext("A workspace cannot contain another workspace: %{ref}",
        ref: ref_text(ref)
      )

  def error_message({:invalid_member, ref}),
    do: gettext("Invalid repository: %{ref}", ref: ref_text(ref))

  def error_message(:vct_unavailable),
    do: gettext("The workspace registry is unavailable. Please try again.")

  def error_message(:vct_link_unresolvable),
    do: gettext("This workspace no longer resolves — relink it, or open one of its repositories.")

  def error_message(reason),
    do: gettext("Could not update the workspace: %{reason}", reason: ref_text(reason))

  @doc """
  Maps a task-launch refusal to its user-facing flash line.
  """
  @spec launch_error_message(term()) :: String.t()
  # zh_CN: 工作区（项目）还没有已解析的仓库，任务未启动，提示去项目设置里添加仓库。
  def launch_error_message(:no_resolved_members),
    do:
      gettext(
        "This workspace has no repository yet. Add one in Workspace Settings before starting a task."
      )

  def launch_error_message(reason), do: error_message(reason)

  @doc """
  A member's resolved absolute OS path, or nil.
  """
  @spec member_path(term()) :: String.t() | nil
  def member_path(member), do: blank_to_nil(field(member, :path))

  @doc """
  A member's VCT point, or nil.
  """
  @spec member_point(term()) :: String.t() | nil
  def member_point(member), do: blank_to_nil(field(member, :point))

  @doc """
  A member's dense one-line secondary fact: its resolved OS path and its VCT
  point joined with " · " when both exist (the point alone when the path is
  unresolved), or nil when the member carries neither.
  """
  @spec member_detail(term()) :: String.t() | nil
  def member_detail(member) do
    case Enum.filter([member_path(member), member_point(member)], &is_binary/1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  @doc """
  A member's stable id, or nil.
  """
  @spec member_id(term()) :: String.t() | nil
  def member_id(member), do: blank_to_nil(field(member, :id))

  @doc """
  A member's role (`"primary"` | `"member"`), defaulting to `"member"`.
  """
  @spec member_role(term()) :: String.t()
  def member_role(member) do
    case field(member, :role) do
      "primary" -> "primary"
      _ -> "member"
    end
  end

  @doc """
  A member's display label: its resolved link name, else its stable id, else
  its VCT point, else nil.
  """
  @spec member_label(term()) :: String.t() | nil
  def member_label(member) do
    blank_to_nil(field(member, :name)) || member_id(member) || member_point(member)
  end

  @doc """
  The entry's members in STORED order (first = primary), tolerant of atom- and
  string-keyed entries/members; `[]` for any other shape.
  """
  @spec members(term()) :: [map()]
  def members(entry) do
    entry
    |> field(:members)
    |> list()
    |> Enum.filter(&is_map/1)
  end

  ## Helpers

  # TOTAL field reader: the atom key wins, the string-key form is the fallback
  # (a JSON-restored entry is string-keyed). Also reads structs
  # (`%EvoGit.VCT.Link{}` carries atom keys only).
  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(_map, _key), do: nil

  defp list(list) when is_list(list), do: list
  defp list(_other), do: []

  defp swap(list, i, j) do
    a = Enum.at(list, i)
    b = Enum.at(list, j)

    list
    |> List.replace_at(i, b)
    |> List.replace_at(j, a)
  end

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: true

  defp blank_to_nil(value) when is_binary(value) do
    if blank?(value), do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
