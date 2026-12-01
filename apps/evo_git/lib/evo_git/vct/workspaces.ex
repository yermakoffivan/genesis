defmodule EvoGit.VCT.Workspaces do
  @moduledoc """
  Internal workspace READ logic for `EvoGit.VCT`.

  This module is an internal helper of `EvoGit.VCT`: it resolves a workspace
  POINT or a BARE workspace name against the CURRENT link table and answers the
  read shapes — `workspace_members/1`'s link structs, the flat
  `workspace_entries/1,2` entries and `workspaces_for/1` — so those reads can
  never disagree. The one member pass and the entry projection live in
  `EvoGit.VCT.WorkspaceEntry`; the mutation logic lives in
  `EvoGit.VCT.WorkspaceAdmin`; the link-table rules stay in
  `EvoGit.VCT.Table`, the link value object in `EvoGit.VCT.Link`, and the
  persist-plus-broadcast funnel in `EvoGit.VCT.Links`.
  """

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Links
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.WorkspaceEntry

  ## Removal

  @doc false
  @spec forget_by_name([Link.t()], String.t()) ::
          {:ok, [Link.t()], Link.t()} | {:error, :not_found}
  def forget_by_name(links, key) do
    case find_by_name(links, String.trim(key)) do
      nil -> {:error, :not_found}
      %Link{point: point} -> Table.remove_by_point(links, point)
    end
  end

  ## Reads

  @doc false
  @spec list([Link.t()], keyword()) :: [Link.t()]
  def list(links, opts) do
    links
    |> Table.workspace_links()
    |> Table.sort_by_recency()
    |> Links.apply_limit(Keyword.get(opts, :limit))
  end

  # ONE call answers the whole roster: every workspace's members are resolved
  # against the same in-memory table, so the caller pays no per-workspace round
  # trip.
  @doc false
  @spec entries([Link.t()], String.t(), keyword()) :: [map()]
  def entries(links, vct_dir, opts) do
    links
    |> Table.workspace_links()
    |> Table.sort_by_recency()
    |> Links.apply_limit(Keyword.get(opts, :limit))
    |> Enum.map(&WorkspaceEntry.entry(links, &1, vct_dir))
  end

  @doc false
  @spec entry([Link.t()], String.t(), term()) ::
          {:ok, map()} | {:error, :not_found | :not_a_workspace | :invalid_point}
  def entry(links, vct_dir, key) do
    case resolve(links, key) do
      {:ok, %{workspace: workspace}} -> {:ok, WorkspaceEntry.entry(links, workspace, vct_dir)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  @spec resolve([Link.t()], term()) ::
          {:ok, map()} | {:error, :not_found | :not_a_workspace | :invalid_point}
  def resolve(links, %VctPath{} = point), do: resolve(links, VctPath.format(point))

  def resolve(links, key) when is_binary(key) do
    trimmed = String.trim(key)

    cond do
      trimmed == "" ->
        {:error, :invalid_point}

      Links.point_string?(trimmed) ->
        with {:ok, point} <- VctPath.canonical(trimmed) do
          workspace_row(links, point)
        end

      path_like?(trimmed) ->
        {:error, :invalid_point}

      true ->
        case find_by_name(links, trimmed) do
          nil -> {:error, :not_found}
          %Link{point: point} -> workspace_row(links, point)
        end
    end
  end

  def resolve(_links, _key), do: {:error, :invalid_point}

  @doc false
  @spec containing([Link.t()], term()) :: [Link.t()]
  def containing(links, project) do
    case workspace_target(links, project) do
      {point, os_path} ->
        links
        |> Table.workspaces_containing(point, os_path)
        |> Table.sort_by_recency()

      :error ->
        []
    end
  end

  @doc false
  @spec find_by_name([Link.t()], String.t()) :: Link.t() | nil
  def find_by_name(links, name) do
    links
    |> Table.workspace_links()
    |> Enum.filter(&name_match?(&1, name))
    |> Table.sort_by_recency()
    |> List.first()
  end

  ## Resolution helpers

  # A workspace is resolved through its POINT (canonicalized), never through an
  # OS path it does not have.
  defp workspace_row(links, point) do
    case Table.find_by_point(links, point) do
      nil ->
        {:error, :not_found}

      %Link{} = link ->
        if Link.workspace?(link),
          do: {:ok, resolution(links, link)},
          else: {:error, :not_a_workspace}
    end
  end

  # The ONE member pass feeds `workspace_members/1`'s LINK-STRUCT shape: the
  # resolved members stay `%Link{}` structs in stored order.
  defp resolution(links, %Link{} = workspace) do
    %{members: members, missing: missing, nested: nested} =
      WorkspaceEntry.resolve(links, workspace)

    %{
      workspace: workspace,
      members: Enum.map(members, fn {link, _ref} -> link end),
      missing: missing,
      nested: nested
    }
  end

  ## Names and points

  defp name_match?(%Link{point: point, name: display}, name),
    do: VctPath.last_segment(point) == name or display == name

  defp path_like?(key), do: String.contains?(key, ["/", "\\"])

  ## `workspaces_for/1` matching

  # The `{point, os_path}` pair a `workspaces_for/1` argument names, enriched
  # from the link table: a project's point contributes its OS path and an OS
  # path contributes its point, so a member naming EITHER form matches.
  defp workspace_target(links, project) do
    case workspace_project_key(project) do
      {:ok, point, os_path} -> enrich_workspace_target(links, point, os_path)
      :error -> :error
    end
  end

  defp workspace_project_key(%VctPath{} = point), do: {:ok, VctPath.format(point), nil}

  defp workspace_project_key(project) when is_binary(project) do
    trimmed = String.trim(project)

    cond do
      trimmed == "" ->
        :error

      Links.point_string?(trimmed) ->
        case VctPath.parse(trimmed) do
          {:ok, point} -> {:ok, VctPath.format(point), nil}
          {:error, _reason} -> :error
        end

      EvoGit.Platform.absolute_path?(trimmed) ->
        {:ok, nil, Table.normalize_os_path(trimmed)}

      true ->
        {:ok, project_point(trimmed), nil}
    end
  rescue
    # `VctPath.format/1` raises `ArgumentError` on an invalid segment, and this
    # predicate takes CALLER-supplied text (a workspace's project ref, which may
    # be an unparseable point); a ref that cannot be canonicalized is `:error`
    # here — a refused lookup — never a crash of the workspace call.
    ArgumentError -> :error
  end

  defp workspace_project_key(_project), do: :error

  defp project_point(name),
    do: VctPath.format(VctPath.join(VctPath.projects(), [Table.point_segment(name)]))

  defp enrich_workspace_target(links, point, os_path) do
    {point, os_path} = enrich_target_point(links, point, os_path)
    enrich_target_path(links, point, os_path)
  end

  defp enrich_target_point(_links, nil, os_path), do: {nil, os_path}

  defp enrich_target_point(links, point, os_path) do
    case Table.find_by_point(links, point) do
      %Link{path: path} when is_binary(path) -> {point, os_path || path}
      _missing -> {point, os_path}
    end
  end

  defp enrich_target_path(_links, point, nil), do: {point, nil}

  defp enrich_target_path(links, point, os_path) do
    case Table.find_by_os_path(links, os_path) do
      %Link{point: linked_point} -> {point || linked_point, os_path}
      nil -> {point, os_path}
    end
  end
end
