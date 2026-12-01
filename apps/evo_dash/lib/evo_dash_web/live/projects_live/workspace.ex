defmodule EvoDashWeb.ProjectsLive.Workspace do
  @moduledoc """
  PURE workspace helpers for the `EvoDashWeb.ProjectsLive` surfaces.

  Under the phase-2 model (`docs/workspace-model.md`) a PROJECT **IS** a
  workspace: one immutable `slug`, one editable display `name`, an optional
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

  @workspace_prefix "vct:///workspaces/"

  @doc """
  The loaded workspace entry whose point is `point`, or nil.
  """
  @spec entry([map()] | term(), term()) :: map() | nil
  def entry(entries, point) when is_list(entries) and is_binary(point) do
    Enum.find(entries, fn
      %{} = candidate -> Map.get(candidate, :point) == point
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

    Enum.find(members, &(Map.get(&1, :role) == "primary")) || List.first(members)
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
  True when a workspace selection cannot launch a task: a workspace entry map
  whose `members` hold no member with a resolved (binary, non-empty) `path`.

  Everything else — `nil`, a non-map, a plain map that is not a workspace entry
  (`%{}`) — is NOT blocked, so a non-workspace selection keeps its own gating.
  """
  @spec launch_blocked?(term()) :: boolean()
  def launch_blocked?(entry) when is_map(entry) do
    Map.has_key?(entry, :members) and resolved_members(entry) == []
  end

  def launch_blocked?(_entry), do: false

  @doc """
  The stored refs that resolve to nothing (`missing`) or name another workspace
  (`nested`), rendered as text, deduped, blanks dropped.
  """
  @spec missing_refs(map() | nil) :: [String.t()]
  def missing_refs(entry) do
    refs =
      case entry do
        %{} = map -> List.wrap(Map.get(map, :missing)) ++ List.wrap(Map.get(map, :nested))
        _ -> []
      end

    refs
    |> Enum.map(&ref_text/1)
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
  end

  @doc """
  The resolved members' display labels (`name`, else `id`, else `path`).
  """
  @spec member_names(map() | nil) :: [String.t()]
  def member_names(entry) do
    entry
    |> resolved_members()
    |> Enum.map(fn member ->
      first_present([Map.get(member, :name), Map.get(member, :id), Map.get(member, :path)])
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  The one-line secondary label under the project name: the description when
  present, else the member names joined with " · ", else nil.
  """
  @spec secondary_line(map() | nil) :: String.t() | nil
  def secondary_line(entry) do
    description =
      case entry do
        %{} = map -> Map.get(map, :description)
        _ -> nil
      end

    cond do
      is_binary(description) and not blank?(description) ->
        String.trim(description)

      true ->
        case member_names(entry) do
          [] -> nil
          names -> Enum.join(names, " · ")
        end
    end
  end

  @doc """
  The workspace's display name: the entry's `name` when present, else the point's
  slug (never an empty string for a usable point).
  """
  @spec display_name(map() | nil, term()) :: String.t()
  def display_name(entry, point) do
    case entry do
      %{} = map ->
        case Map.get(map, :name) do
          name when is_binary(name) and name != "" -> name
          _ -> slug(point)
        end

      _ ->
        slug(point)
    end
  end

  @doc """
  The immutable point slug: the point's last segment, sanitized to
  `[A-Za-z0-9_-]` and trimmed of separators; an empty result falls back to the
  raw point.
  """
  @spec slug(term()) :: String.t()
  def slug(point) when is_binary(point) do
    point
    |> String.replace_prefix(@workspace_prefix, "")
    |> String.replace(~r/[^A-Za-z0-9_-]/, "-")
    |> String.trim("-")
    |> case do
      "" -> point
      slug -> slug
    end
  end

  def slug(_point), do: ""

  @doc """
  The member ids in STORED order (blanks dropped).
  """
  @spec ordered_member_ids(map() | nil) :: [String.t()]
  def ordered_member_ids(entry) do
    entry
    |> members()
    |> Enum.map(&Map.get(&1, :id))
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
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
    do: gettext("This project no longer exists.")

  def error_message(:not_a_workspace),
    do: gettext("This project is not a workspace.")

  def error_message(:invalid_point),
    do: gettext("This project has an invalid VCT point.")

  def error_message(:invalid_name),
    do: gettext("Enter a project name.")

  def error_message(:invalid_slug),
    do: gettext("This project has an invalid slug.")

  def error_message(:no_members),
    do: gettext("Add at least one repository to this project.")

  def error_message(:invalid_members),
    do: gettext("The project's repositories are invalid.")

  def error_message(:invalid_member_order),
    do: gettext("The project's repository order is invalid.")

  def error_message(:member_exists),
    do: gettext("That repository is already part of this project.")

  def error_message(:member_not_found),
    do: gettext("That repository is not part of this project.")

  def error_message(:last_member),
    do: gettext("A project needs at least one repository.")

  def error_message({:member_is_workspace, ref}),
    do:
      gettext("A project cannot contain another project: %{ref}",
        ref: ref_text(ref)
      )

  def error_message({:invalid_member, ref}),
    do: gettext("Invalid repository: %{ref}", ref: ref_text(ref))

  def error_message(:vct_unavailable),
    do: gettext("The project registry is unavailable. Please try again.")

  def error_message(:vct_link_unresolvable),
    do: gettext("This project no longer resolves — relink it, or open one of its repositories.")

  def error_message(reason),
    do: gettext("Could not update the project: %{reason}", reason: ref_text(reason))

  @doc """
  Maps a task-launch refusal to its user-facing flash line.
  """
  @spec launch_error_message(term()) :: String.t()
  # zh_CN: 工作区（项目）还没有已解析的仓库，任务未启动，提示去项目设置里添加仓库。
  def launch_error_message(:no_resolved_members),
    do:
      gettext(
        "This project has no repository yet. Add one in Project Settings before starting a task."
      )

  def launch_error_message(reason), do: error_message(reason)

  @doc """
  A member's resolved absolute OS path, or nil.
  """
  @spec member_path(term()) :: String.t() | nil
  def member_path(member) when is_map(member), do: blank_to_nil(Map.get(member, :path))
  def member_path(_member), do: nil

  @doc """
  A member's role (`"primary"` | `"member"`), defaulting to `"member"`.
  """
  @spec member_role(term()) :: String.t()
  def member_role(member) when is_map(member) do
    case Map.get(member, :role) do
      "primary" -> "primary"
      _ -> "member"
    end
  end

  def member_role(_member), do: "member"

  @doc """
  A member's display label: its resolved link name, else its id, else nil.
  """
  @spec member_label(term()) :: String.t() | nil
  def member_label(member) when is_map(member) do
    blank_to_nil(Map.get(member, :name)) || blank_to_nil(Map.get(member, :id))
  end

  def member_label(_member), do: nil

  ## Helpers

  defp members(entry) when is_map(entry), do: List.wrap(Map.get(entry, :members))
  defp members(_entry), do: []

  defp swap(list, i, j) do
    a = Enum.at(list, i)
    b = Enum.at(list, j)

    list
    |> List.replace_at(i, b)
    |> List.replace_at(j, a)
  end

  defp first_present(values) do
    Enum.find(values, fn
      value when is_binary(value) -> not blank?(value)
      _ -> false
    end)
  end

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: true

  defp blank_to_nil(value) when is_binary(value) do
    if blank?(value), do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
