defmodule EvoDashWeb.ProjectsLive.WorkspaceEdit do
  @moduledoc """
  The OFF-PROCESS workspace flows of `EvoDashWeb.ProjectsLive`.

  Every function here runs inside an `EvoDash.SafeCall` child (spawned by
  `EvoDashWeb.ProjectsLive.ProjectFlow.request_open/3` or the page's mutation
  handlers), so it may perform the bounded `EvoDash.NodeContext` round-trips and
  filesystem checks a LiveView must never do itself. Nothing here touches a
  socket: each function answers `{:ok, entry | nil} | {:error, reason}` and the
  page maps a refusal through `EvoDashWeb.ProjectsLive.Workspace.error_message/1`.

  A workspace groups one or more projects (`docs/workspace-model.md`): opening a
  repository means finding the workspace whose member list covers it, or
  creating one from that repository as its primary member.

  The display NAME never moves a workspace; the slug (the point's last
  segment, hence the registry primary key) moves ONLY through
  `save_details_with_slug/6` → `EvoDash.NodeContext.change_workspace_slug/3`,
  never through a rename or a whole-value upsert. The slug rules apply to a
  CHANGE only: an untouched (or trimmed-equal) draft is never validated, so a
  legacy workspace whose stored slug carries spaces stays editable.
  """

  alias EvoDash.NodeContext
  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.ProjectFlow
  alias EvoDashWeb.ProjectsLive.Workspace

  @doc """
  Resolves selection `value` to its workspace entry on `node`.

  A workspace point resolves the loaded entry; a project point or an absolute
  OS path resolves the workspace that owns it — linking the repository and
  creating (or finding) its workspace when the registry has none.

  Refusal vocabulary: a point that resolves to nothing answers
  `{:error, :not_found}` (the workspace really is gone), while a blank or
  otherwise unusable NON-point value answers `{:error, {:invalid_member, value}}`
  — a typed path that does not exist here is an invalid selection, never a
  vanished project.
  """
  @spec resolve_open(node(), term()) :: {:ok, map() | nil} | {:error, term()}
  def resolve_open(node, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        {:error, {:invalid_member, value}}

      DraftScope.workspace_point?(trimmed) ->
        resolve_workspace_point(node, trimmed)

      DraftScope.point?(trimmed) ->
        open_path(node, trimmed)

      true ->
        with {:ok, path} <- normalize(node, trimmed),
             true <- NodeContext.dir?(node, path) do
          open_path(node, path)
        else
          _ -> {:error, {:invalid_member, value}}
        end
    end
  end

  def resolve_open(_node, value), do: {:error, {:invalid_member, value}}

  @doc """
  Adds one repository to the workspace at `point`.

  An OS path must exist on `node` (else `{:error, :repository_not_found}`) and
  is linked before being added as a member ref; a project point is added as-is.
  Core refusals pass through verbatim.
  """
  @spec add_member(node(), term(), term()) :: {:ok, map()} | {:error, term()}
  def add_member(node, point, value) do
    case Workspace.member_ref(value, node) do
      {:ok, %{"path" => path}} ->
        add_path_member(node, point, path)

      {:ok, %{"point" => ref_point}} ->
        NodeContext.add_workspace_member(node, point, %{"point" => ref_point}, [])

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Removes one member (selected by member id) from the workspace at `point`.
  """
  @spec remove_member(node(), term(), term()) :: {:ok, map()} | {:error, term()}
  def remove_member(node, point, member_id) do
    NodeContext.remove_workspace_member(node, point, member_id)
  end

  @doc """
  Moves one member one step up/down in the workspace's stored order.

  `member_ids` is the CURRENT order the page holds; an unchanged order (an
  unknown id, or a move clamped at an end) answers `{:ok, nil}` with no write.
  """
  @spec move_member(node(), term(), term(), term(), [String.t()] | term()) ::
          {:ok, map() | nil} | {:error, term()}
  def move_member(node, point, member_id, direction, member_ids) when is_list(member_ids) do
    case Workspace.move(member_ids, member_id, direction) do
      ^member_ids -> {:ok, nil}
      new_ids -> NodeContext.reorder_workspace_members(node, point, new_ids)
    end
  end

  def move_member(_node, _point, _member_id, _direction, _member_ids), do: {:ok, nil}

  @doc """
  Saves the workspace's editable details.

  The display `name` is written only when it is non-blank AND differs from
  `current_name`; a blank name is refused with `{:error, :invalid_name}`. The
  `description` is always written (the core normalizes a blank value to nil).
  The display NAME never moves the point: the slug changes ONLY through
  `save_details_with_slug/6` (which delegates to `change_workspace_slug/2` in
  the core). Answers the last `{:ok, entry}` or `{:ok, nil}` when nothing
  changed.
  """
  @spec save_details(node(), term(), term(), term(), term()) ::
          {:ok, map() | nil} | {:error, term()}
  def save_details(node, point, name, description, current_name) do
    trimmed = trimmed_name(name)

    cond do
      is_nil(trimmed) ->
        {:error, :invalid_name}

      trimmed == current_name ->
        NodeContext.set_workspace_description(node, point, description)

      true ->
        case NodeContext.rename_workspace(node, point, trimmed) do
          {:ok, _entry} -> NodeContext.set_workspace_description(node, point, description)
          {:error, _reason} = error -> error
        end
    end
  end

  @doc """
  Saves the editable details AND, when the user actually CHANGED it, the
  workspace slug.

  The slug rules apply to a CHANGE only: a `nil` draft, a blank draft or a
  trimmed value equal to the point's current slug is passed through WITHOUT
  validation, so a legacy workspace whose stored slug carries spaces (creation
  derives the slug from the display name) stays renameable.

  For a real change the order is deliberate:

    1. the trimmed new slug must be ONE canonical VCT segment
       (`Workspace.valid_slug?/1`), else nothing is written and the answer is
       `{:error, :invalid_slug}`;
    2. `save_details/5` (display name + description) runs against the CURRENT
       point, so a name refusal leaves the URL/point untouched;
    3. `EvoDash.NodeContext.change_workspace_slug/3` moves the point — its
       `{:ok, new_entry}` (or refusal) is the answer.

  An unchanged slug answers the step-2 (`save_details/5`) result unchanged.
  """
  @spec save_details_with_slug(node(), term(), term(), term(), term(), term()) ::
          {:ok, map() | nil} | {:error, term()}
  def save_details_with_slug(node, point, name, description, current_name, new_slug) do
    case changed_slug(new_slug, Workspace.slug(point)) do
      :unchanged ->
        save_details(node, point, name, description, current_name)

      {:changed, slug} ->
        with :ok <- validate_slug(slug),
             {:ok, _saved} <- save_details(node, point, name, description, current_name) do
          NodeContext.change_workspace_slug(node, point, slug)
        end
    end
  end

  ## Helpers

  # The slug the user actually asked for: `:unchanged` for a missing/blank
  # draft and for a trimmed value equal to the CURRENT slug (never validated),
  # else the trimmed new slug.
  defp changed_slug(nil, _current), do: :unchanged

  defp changed_slug(new_slug, current) do
    case trimmed_name(new_slug) do
      nil -> :unchanged
      ^current -> :unchanged
      slug -> {:changed, slug}
    end
  end

  defp validate_slug(slug) do
    if Workspace.valid_slug?(slug), do: :ok, else: {:error, :invalid_slug}
  end

  # The ONE remaining `:not_found` source: a POINT that no loaded entry covers
  # — the workspace genuinely is gone. Every other refusal (`:repository_not_found`,
  # `{:invalid_member, value}`) names the actual problem instead.
  defp resolve_workspace_point(node, point) do
    entries = NodeContext.workspace_entries(node)

    case Workspace.entry(entries, point) do
      nil -> {:error, :not_found}
      entry -> {:ok, entry}
    end
  end

  # The workspace that OWNS `path`, or a workspace created from it as the
  # primary member. `workspace_for_path/2` answers the covering workspace for a
  # project point, a bare name or an absolute path.
  defp open_path(node, path) do
    case NodeContext.workspace_for_path(node, path) do
      {:ok, entry} -> {:ok, entry}
      {:error, :not_found} -> create_from_path(node, path)
      other -> other
    end
  end

  defp create_from_path(node, path) do
    name = Path.basename(path)

    with {:ok, link} <- NodeContext.link_project(node, path, name),
         {:ok, _link} <-
           NodeContext.create_workspace(node, name, nil, [member_ref_for(path, link)], []) do
      NodeContext.workspace_for_path(node, workspace_key(link, path))
    end
  end

  defp add_path_member(node, point, path) do
    if NodeContext.dir?(node, path) do
      with {:ok, link} <- NodeContext.link_project(node, path, Path.basename(path)) do
        NodeContext.add_workspace_member(node, point, member_ref_for(path, link), [])
      end
    else
      # The path itself is what is wrong (the member ref was well-formed), so
      # this is NOT a workspace/point lookup miss — never `:not_found`, which
      # the page renders as "This project no longer exists."
      {:error, :repository_not_found}
    end
  end

  # The member ref of a just-linked repository: the project point when the link
  # carries one (always, for a real registry link), else the bare path.
  defp member_ref_for(path, link) do
    case Map.get(link, :point) do
      point when is_binary(point) and point != "" -> %{"path" => path, "point" => point}
      _ -> %{"path" => path}
    end
  end

  defp workspace_key(link, path) do
    case Map.get(link, :point) do
      point when is_binary(point) and point != "" -> point
      _ -> path
    end
  end

  defp normalize(node, value) do
    if node in [nil, node()],
      do: ProjectFlow.normalize_project_path(value),
      else: ProjectFlow.normalize_remote_project_path(node, value)
  end

  defp trimmed_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed_name(_name), do: nil
end
