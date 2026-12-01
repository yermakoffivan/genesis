defmodule EvoGit.VCT.WorkspaceAdmin do
  @moduledoc """
  Internal WORKSPACE mutation logic for `EvoGit.VCT`.

  This module is an internal helper of `EvoGit.VCT`: it turns the workspace
  mutation requests into `{:reply, reply, state}` tuples, using the pure table
  rules in `EvoGit.VCT.Table`, the link value object in `EvoGit.VCT.Link`, the
  one member pass in `EvoGit.VCT.WorkspaceEntry` and the persist-plus-broadcast
  funnel in `EvoGit.VCT.Links`.

  Every successful mutation commits through `EvoGit.VCT.Links.commit/4` — one
  persist, one `{:vct_updated, node()}` broadcast, then the materialization
  op — and replies with the POST-mutation entry built by
  `EvoGit.VCT.WorkspaceEntry.entry/3`. A NO-OP (nothing actually changed) never
  persists, never broadcasts and never churns `last_opened_at`.

  A workspace's `slug` is the point's last segment and is IMMUTABLE: it is
  pinned at creation (from `opts[:slug]` or the display name) and never
  recomputed from the display name afterwards.
  """

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Links
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.WorkspaceEntry
  alias EvoGit.VCT.Workspaces

  ## Create

  @doc false
  @spec handle_create(map(), term(), term(), term(), keyword()) :: {:reply, term(), map()}
  def handle_create(state, name, description, members, opts) do
    with {:ok, refs} <- strict_members(members),
         {:ok, display_name} <- create_name(state.links, name, refs),
         {:ok, slug} <- create_slug(display_name, opts) do
      point = workspace_point(slug)
      description = Table.normalize_description(description)

      case Table.find_by_point(state.links, point) do
        %Link{} = existing ->
          candidate =
            build_workspace(point, display_name, description, refs, existing.last_opened_at)

          if same_payload?(existing, candidate) do
            {:reply, {:ok, existing}, state}
          else
            links = Table.put_workspace(state.links, candidate)
            Links.commit(state, links, {:ok, candidate}, [{:materialize, candidate}])
          end

        nil ->
          link = build_workspace(point, display_name, description, refs, DateTime.utc_now())
          links = Table.put_workspace(state.links, link)
          Links.commit(state, links, {:ok, link}, [{:materialize, link}])
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp strict_members(members) when is_list(members) do
    if members == [] do
      {:error, :no_members}
    else
      case Link.normalize_members(members) do
        {:ok, refs} -> {:ok, refs}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp strict_members(_members), do: {:error, :no_members}

  defp create_name(links, name, [first | _rest]) do
    case Table.normalize_name(name) do
      nil -> derive_name(links, first)
      normalized -> {:ok, normalized}
    end
  end

  defp create_name(_links, _name, _refs), do: {:error, :invalid_name}

  # The display name defaults at creation to the FIRST member's repository
  # directory name.
  defp derive_name(links, ref) do
    base =
      case Table.member_link(links, ref) do
        {:ok, %Link{path: path}} when is_binary(path) and path != "" ->
          Table.path_basename(path)

        _missing_or_nested ->
          ref_name(ref)
      end

    case Table.normalize_name(base) do
      nil -> {:error, :invalid_name}
      normalized -> {:ok, normalized}
    end
  end

  defp ref_name(ref) do
    case fetch_string(ref, "path") do
      path when is_binary(path) and path != "" -> Table.path_basename(path)
      _missing -> point_segment(fetch_string(ref, "point"))
    end
  end

  defp create_slug(display_name, opts) do
    case Keyword.get(opts, :slug) do
      nil ->
        {:ok, Table.point_segment(display_name)}

      slug ->
        if VctPath.valid_segment?(slug), do: {:ok, slug}, else: {:error, :invalid_slug}
    end
  end

  defp workspace_point(slug), do: VctPath.format(VctPath.join(VctPath.workspaces(), [slug]))

  # A replacement keeps the existing row's `last_opened_at` VERBATIM (even
  # `nil`); only a brand-new row gets a timestamp.
  defp build_workspace(point, name, description, members, last_opened_at) do
    %Link{
      point: point,
      path: nil,
      name: name,
      kind: "workspace",
      last_opened_at: last_opened_at,
      members: members,
      description: description
    }
  end

  # The payload identity ignores ids/roles (they are derivation, not intent) and
  # compares name, description and ordered {point, path} pairs.
  defp same_payload?(%Link{} = existing, %Link{} = candidate) do
    existing.name == candidate.name and
      existing.description == candidate.description and
      member_pairs(existing.members) == member_pairs(candidate.members)
  end

  defp member_pairs(members) when is_list(members) do
    Enum.map(members, fn ref ->
      case Link.member(ref) do
        {:ok, %{"point" => point, "path" => path}} ->
          {point, path}

        {:error, _reason} ->
          {fetch_string(ref, "point"), fetch_string(ref, "path")}
      end
    end)
  end

  defp member_pairs(_members), do: []

  ## Rename / description

  @doc false
  @spec handle_rename(map(), term(), term()) :: {:reply, term(), map()}
  def handle_rename(state, key, name) do
    with {:ok, %Link{} = workspace} <- resolve_workspace(state.links, key),
         {:ok, normalized} <- require_name(name) do
      if workspace.name == normalized do
        {:reply, {:ok, WorkspaceEntry.entry(state.links, workspace, state.vct_dir)}, state}
      else
        updated = %{workspace | name: normalized}
        commit_entry(state, updated, [{:materialize, updated}])
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @doc false
  @spec handle_set_description(map(), term(), term()) :: {:reply, term(), map()}
  def handle_set_description(state, key, description) do
    with {:ok, %Link{} = workspace} <- resolve_workspace(state.links, key) do
      normalized = Table.normalize_description(description)

      if workspace.description == normalized do
        {:reply, {:ok, WorkspaceEntry.entry(state.links, workspace, state.vct_dir)}, state}
      else
        updated = %{workspace | description: normalized}
        commit_entry(state, updated, [{:materialize, updated}])
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  ## Membership

  @doc false
  @spec handle_add_member(map(), term(), term(), keyword()) :: {:reply, term(), map()}
  def handle_add_member(state, key, ref, opts) do
    with {:ok, %Link{} = workspace} <- resolve_workspace(state.links, key),
         {:ok, new_ref} <- Link.member(ref) do
      current = WorkspaceEntry.normalize_members(state.links, workspace.members)

      if duplicate_member?(state.links, current, new_ref) do
        {:reply, {:error, :member_exists}, state}
      else
        candidates =
          current
          |> insert_new_member(new_ref, Keyword.get(opts, :position))
          |> then(&WorkspaceEntry.normalize_members(state.links, &1))

        updated = %{workspace | members: candidates}
        commit_entry(state, updated, [{:materialize, updated}])
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The primary is POSITIONAL (`docs/workspace-model.md` §1: the FIRST member is
  # `"primary"`), so inserting at position 0 promotes the new member and demotes
  # the previous primary. Any other position appends a `"member"`.
  defp insert_new_member(current, ref, position) do
    pos = normalize_position(position, length(current))
    new_ref = Map.put(ref, "role", if(pos == 0, do: "primary", else: "member"))
    current = if pos == 0, do: Enum.map(current, &Map.put(&1, "role", "member")), else: current
    List.insert_at(current, pos, new_ref)
  end

  defp normalize_position(position, length) when is_integer(position),
    do: position |> max(0) |> min(length)

  defp normalize_position(_position, length), do: length

  # Two refs name the SAME repository when they RESOLVE to it: the same non-nil
  # point, the same normalized absolute path, or one ref's point resolving to
  # the other ref's path. Resolution goes through `Table.member_link/2` — the
  # same helper the read pass uses — so a repository added by its
  # `vct:///projects/<n>` point after it was added by absolute path collides
  # (`{:error, :member_exists}`) instead of minting a second member.
  defp duplicate_member?(links, members, ref) do
    target = member_target(links, ref)
    Enum.any?(members, fn member -> same_target?(member_target(links, member), target) end)
  end

  defp member_target(links, ref) do
    point = member_point(ref) || resolved_point(links, ref)
    path = path_form(member_path(ref) || resolved_path(links, ref))
    {point, path}
  end

  defp same_target?({point, path}, {other_point, other_path}) do
    same_point?(point, other_point) or same_path?(path, other_path)
  end

  defp same_point?(point, point) when is_binary(point), do: true
  defp same_point?(_point, _other), do: false

  defp same_path?(path, path) when is_binary(path), do: true
  defp same_path?(_path, _other), do: false

  defp path_form(path) when is_binary(path),
    do: path |> Table.normalize_os_path() |> Table.comparison_form()

  defp path_form(_path), do: nil

  @doc false
  @spec handle_remove_member(map(), term(), term()) :: {:reply, term(), map()}
  def handle_remove_member(state, key, member_id_or_ref) do
    with {:ok, %Link{} = workspace} <- resolve_workspace(state.links, key) do
      refs = WorkspaceEntry.normalize_members(state.links, workspace.members)
      index = Enum.find_index(refs, &member_matches?(&1, member_id_or_ref, state.links))

      cond do
        is_nil(index) ->
          {:reply, {:error, :member_not_found}, state}

        length(refs) <= 1 ->
          {:reply, {:error, :last_member}, state}

        true ->
          remaining = refs |> List.delete_at(index) |> ensure_primary()
          updated = %{workspace | members: remaining}
          commit_entry(state, updated, [{:materialize, updated}])
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # A workspace always has exactly one primary: promote the FIRST remaining
  # member when the removal took the primary away.
  defp ensure_primary([]), do: []

  defp ensure_primary([first | rest] = members) do
    if Enum.any?(members, &(&1["role"] == "primary")) do
      members
    else
      [Map.put(first, "role", "primary") | rest]
    end
  end

  @doc false
  @spec handle_reorder(map(), term(), term()) :: {:reply, term(), map()}
  def handle_reorder(state, key, member_ids) do
    with {:ok, %Link{} = workspace} <- resolve_workspace(state.links, key) do
      refs = WorkspaceEntry.normalize_members(state.links, workspace.members)
      current_ids = Enum.map(refs, & &1["id"])

      cond do
        not valid_order?(current_ids, member_ids) ->
          {:reply, {:error, :invalid_member_order}, state}

        current_ids == member_ids ->
          {:reply, {:ok, WorkspaceEntry.entry(state.links, workspace, state.vct_dir)}, state}

        true ->
          reordered =
            member_ids
            |> Enum.map(&Enum.find(refs, fn ref -> ref["id"] == &1 end))
            |> assign_roles()

          updated = %{workspace | members: reordered}
          commit_entry(state, updated, [{:materialize, updated}])
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The primary is POSITIONAL: after a reorder the member at index 0 is
  # `"primary"` and every other member is `"member"` — a reorder that moves the
  # primary away demotes it and promotes the new first member.
  defp assign_roles(members) do
    members
    |> Enum.with_index()
    |> Enum.map(fn {ref, index} ->
      Map.put(ref, "role", if(index == 0, do: "primary", else: "member"))
    end)
  end

  defp valid_order?(current_ids, member_ids) when is_list(member_ids) do
    Enum.frequencies(current_ids) == Enum.frequencies(member_ids)
  end

  defp valid_order?(_current_ids, _member_ids), do: false

  ## Delete

  @doc false
  @spec handle_delete(map(), term()) :: {:reply, term(), map()}
  def handle_delete(state, key) do
    with {:ok, %Link{point: point}} <- resolve_workspace(state.links, key),
         {:ok, links, _removed} <- Table.remove_by_point(state.links, point) do
      # Members and their project/reserved links stay untouched.
      Links.commit(state, links, :ok, [{:delete_workspace, point}])
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  ## workspace_for_path

  @doc false
  @spec handle_workspace_for_path(map(), term()) :: {:reply, term(), map()}
  def handle_workspace_for_path(state, path_or_point) do
    links = state.links

    result =
      if Table.workspace_point?(path_or_point) do
        workspace_point_row(links, path_or_point)
      else
        by_member_or_path(links, path_or_point)
      end

    case result do
      {:ok, %Link{} = workspace} ->
        {:reply, {:ok, WorkspaceEntry.entry(links, workspace, state.vct_dir)}, state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  defp workspace_point_row(links, point) do
    with {:ok, canonical} <- VctPath.canonical(point),
         %Link{} = link <- Table.find_by_point(links, canonical),
         true <- Link.workspace?(link) do
      {:ok, link}
    else
      _missing -> :error
    end
  end

  defp by_member_or_path(links, key) do
    case member_or_path_target(key) do
      {:point, point} -> find_workspace_by_member_point(links, point)
      {:path, path} -> find_workspace_by_member_path(links, path)
      :error -> :error
    end
  end

  defp member_or_path_target(%VctPath{} = point), do: {:point, VctPath.format(point)}

  defp member_or_path_target(key) when is_binary(key) do
    trimmed = String.trim(key)

    cond do
      trimmed == "" ->
        :error

      Links.point_string?(trimmed) ->
        case VctPath.canonical(trimmed) do
          {:ok, point} -> {:point, point}
          {:error, _reason} -> :error
        end

      EvoGit.Platform.absolute_path?(trimmed) ->
        {:path, Table.normalize_os_path(trimmed)}

      true ->
        :error
    end
  end

  defp member_or_path_target(_key), do: :error

  # Newest first; a member point (stored or resolved) selects the owning
  # workspace.
  defp find_workspace_by_member_point(links, point) do
    links
    |> Table.workspace_links()
    |> Table.sort_by_recency()
    |> Enum.find_value(fn workspace ->
      if workspace_covers_point?(links, workspace, point), do: {:ok, workspace}, else: nil
    end)
    |> case do
      {:ok, _workspace} = ok -> ok
      _missing -> :error
    end
  end

  defp workspace_covers_point?(links, workspace, point) do
    links
    |> WorkspaceEntry.normalize_members(workspace.members)
    |> Enum.any?(fn ref -> member_point(ref) == point or resolved_point(links, ref) == point end)
  end

  # The LONGEST matching member path wins; newest workspace on ties.
  defp find_workspace_by_member_path(links, path) do
    target = Table.comparison_form(path)

    links
    |> Table.workspace_links()
    |> Table.sort_by_recency()
    |> Enum.reduce(nil, fn workspace, best ->
      case longest_member_path(links, workspace, target) do
        nil ->
          best

        {_member_path, length} ->
          case best do
            nil -> {workspace, length}
            {_best_workspace, best_length} when length > best_length -> {workspace, length}
            _best -> best
          end
      end
    end)
    |> case do
      {workspace, _length} -> {:ok, workspace}
      nil -> :error
    end
  end

  defp longest_member_path(links, workspace, target) do
    links
    |> WorkspaceEntry.normalize_members(workspace.members)
    |> Enum.flat_map(fn ref -> [member_path(ref), resolved_path(links, ref)] end)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn path -> {path, Table.comparison_form(path)} end)
    |> Enum.filter(fn {_path, comparison} -> path_boundary_match?(comparison, target) end)
    |> Enum.max_by(fn {_path, comparison} -> byte_size(comparison) end, fn -> nil end)
  end

  defp path_boundary_match?("/", target), do: String.starts_with?(target, "/")

  defp path_boundary_match?(comparison, target),
    do: comparison == target or String.starts_with?(target, comparison <> "/")

  ## Member selectors

  defp member_matches?(ref, selector, links) when is_binary(selector) do
    cond do
      ref["id"] == selector ->
        true

      Links.point_string?(selector) ->
        member_point(ref) == canonical_point(selector)

      EvoGit.Platform.absolute_path?(String.trim(selector)) ->
        member_path_match?(ref, links, selector)

      true ->
        false
    end
  end

  defp member_matches?(ref, %{} = selector, _links) do
    id = fetch_string(selector, "id")
    point = fetch_string(selector, "point")
    path = fetch_string(selector, "path")

    cond do
      is_binary(id) and String.trim(id) != "" ->
        ref["id"] == id

      is_binary(point) and not is_nil(member_point(ref)) ->
        member_point(ref) == canonical_point(point)

      is_binary(path) and not is_nil(member_path(ref)) ->
        Table.comparison_form(member_path(ref)) ==
          Table.comparison_form(Table.normalize_os_path(String.trim(path)))

      true ->
        false
    end
  end

  defp member_matches?(_ref, _selector, _links), do: false

  defp member_path_match?(ref, links, selector_path) do
    target =
      selector_path |> String.trim() |> Table.normalize_os_path() |> Table.comparison_form()

    [member_path(ref), resolved_path(links, ref)]
    |> Enum.reject(&is_nil/1)
    |> Enum.any?(fn path -> Table.comparison_form(path) == target end)
  end

  ## Shared helpers

  defp resolve_workspace(links, key) do
    case Workspaces.resolve(links, key) do
      {:ok, %{workspace: %Link{} = workspace}} -> {:ok, workspace}
      {:error, reason} -> {:error, reason}
    end
  end

  defp require_name(name) do
    case Table.normalize_name(name) do
      nil -> {:error, :invalid_name}
      normalized -> {:ok, normalized}
    end
  end

  defp commit_entry(state, %Link{} = workspace, ops) do
    links = Table.put_workspace(state.links, workspace)
    entry = WorkspaceEntry.entry(links, workspace, state.vct_dir)
    Links.commit(state, links, {:ok, entry}, ops)
  end

  defp member_point(ref) do
    case fetch_string(ref, "point") do
      point when is_binary(point) -> canonical_point(point)
      _missing -> nil
    end
  end

  defp canonical_point(point) do
    case VctPath.canonical(point) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> nil
    end
  end

  defp member_path(ref) do
    case fetch_string(ref, "path") do
      path when is_binary(path) ->
        if String.trim(path) == "", do: nil, else: Table.normalize_os_path(path)

      _missing ->
        nil
    end
  end

  defp resolved_point(links, ref) do
    case Table.member_link(links, ref) do
      {:ok, %Link{point: point}} -> point
      _missing_or_nested -> nil
    end
  end

  defp resolved_path(links, ref) do
    case Table.member_link(links, ref) do
      {:ok, %Link{path: path}} when is_binary(path) -> path
      _missing_or_nested -> nil
    end
  end

  defp point_segment(point) when is_binary(point) do
    case VctPath.parse(point) do
      {:ok, %VctPath{segments: segments}} -> List.last(segments)
      {:error, _reason} -> nil
    end
  end

  defp point_segment(_point), do: nil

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
