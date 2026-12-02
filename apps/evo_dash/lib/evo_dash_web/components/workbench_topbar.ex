defmodule EvoDashWeb.WorkbenchTopBar do
  @moduledoc """
  The workbench layout's nonvisual GitHub context provider.

  The LiveComponent id remains `workbench-top-actions` for shell mounts and
  refresh updates; its DOM wrapper is `workbench-github-context`. It mounts
  `EvoDashWeb.WorkbenchGitHub`, the single owner of the Issues modal, and
  supplies the selected workspace's primary repository path and connection gate.

  The selection is `active_project_path || project || cached`, where the
  transport-scoped `:active_project` cache only matches the selected node.
  Workspace points resolve against that node's registry in a guarded async read;
  a `vct:` point is never used as a repository path.
  """

  use EvoDashWeb, :live_component

  alias EvoDash.{NodeContext, SafeCall, WorkbenchSidebarCache}
  alias EvoDashWeb.{DraftScope, RemoteGateComponents, WorkbenchComponent}
  alias EvoDashWeb.ProjectsLive.Workspace

  @attrs [
    :project,
    :active_project_path,
    :node_id,
    :current_node,
    :targets,
    :statuses,
    :git_project,
    :launch
  ]

  attr(:project, :string, default: nil)
  attr(:active_project_path, :string, default: nil)
  attr(:node_id, :string, default: nil)
  attr(:current_node, :atom, default: nil)
  attr(:targets, :list, default: [])
  attr(:statuses, :map, default: %{})
  attr(:git_project, :string, default: nil)
  attr(:launch, :map, default: %{})
  attr(:refresh, :boolean, default: false)

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       project: nil,
       active_project_path: nil,
       selection: nil,
       node_id: nil,
       current_node: nil,
       targets: [],
       statuses: %{},
       git_project: nil,
       launch: %{},
       refresh: false,
       registry_scope: nil,
       registry_request: nil,
       registry_entries: []
     )}
  end

  @impl true
  def update(assigns, socket) do
    # Forward a one-shot refresh to WorkbenchGitHub for this render only.
    refresh? = Map.get(assigns, :refresh, false)
    socket = socket |> assign(Map.take(assigns, @attrs)) |> resolve_active_project()
    hosts = WorkbenchComponent.hosts(socket.assigns.targets || [], socket.assigns.statuses || %{})
    scope = registry_scope(socket.assigns, hosts)

    socket =
      if refresh? or socket.assigns.registry_scope != scope do
        entries = if refresh?, do: [], else: seed_entries(socket, hosts, scope)
        assign(socket, registry_scope: scope, registry_request: nil, registry_entries: entries)
      else
        socket
      end

    {:ok, socket |> assign(:refresh, refresh?) |> maybe_read_registry()}
  end

  # The request key is unique even across refreshes of the same scope. A late
  # result cannot supply a path for a different node or selection.
  @impl true
  def handle_async({:workbench_registry, _ref} = request, result, socket) do
    if socket.assigns.registry_request == request do
      {:noreply, assign(socket, :registry_entries, async_entries(result))}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="workbench-github-context" class="contents">
      <.live_component
        module={EvoDashWeb.WorkbenchGitHub}
        id="workbench-github-owner"
        project={@selection}
        active_project_path={@selection}
        git_project={@git_project}
        detection_path={detection_path(@selection, @registry_entries)}
        current_node_id={@node_id}
        current_node={@current_node}
        targets={@targets}
        statuses={@statuses}
        gate_active?={gate_active?(@node_id, @statuses)}
        launch_assigns={@launch}
        refresh={@refresh}
      />
    </div>
    """
  end

  @doc """
  Resolves the GitHub selection: `active_project_path || project || cached`.

  `cached` has the stored shape `{node_id, selection}`. An entry for another
  node is ignored; when no source carries a selection, returns nil.
  """
  @spec resolve_selection(term(), term(), term(), term()) :: term()
  def resolve_selection(active_project_path, project, cached, node_id) do
    active_project_path || project || cached_selection(cached, node_id)
  end

  defp cached_selection({cached_node_id, selection}, node_id)
       when cached_node_id == node_id and is_binary(selection) and selection != "",
       do: selection

  defp cached_selection(_cached, _node_id), do: nil

  defp resolve_active_project(socket) do
    node_id = socket.assigns.node_id

    selection =
      resolve_selection(
        socket.assigns.active_project_path,
        socket.assigns.project,
        WorkbenchSidebarCache.get(socket, :active_project),
        node_id
      )

    if is_binary(selection) and selection != "" do
      WorkbenchSidebarCache.put(socket, :active_project, {node_id, selection})
    end

    assign(socket, :selection, selection)
  end

  defp gate_active?(node_id, statuses) do
    RemoteGateComponents.gate_active?(%{
      current_node_id: node_id,
      remote_status: Map.get(statuses || %{}, node_id)
    })
  end

  defp registry_scope(%{selection: selection, node_id: node_id, current_node: node}, hosts) do
    if DraftScope.point?(selection) and not is_nil(node) and
         Enum.any?(hosts, &(&1.id == node_id and &1.node == node)) do
      {node_id, node, selection}
    end
  end

  # Seed only from the sidebar's matching full roster. This read only covers
  # one host, so its result must never replace that shared all-host cache.
  defp seed_entries(socket, hosts, {node_id, _node, _selection}) do
    case WorkbenchSidebarCache.get(socket, :project_registry) do
      {^hosts, %{^node_id => entries}} when is_list(entries) -> entries
      _ -> []
    end
  end

  defp seed_entries(_socket, _hosts, nil), do: []

  # A seed is provisional, including when it's empty: always start one real
  # read per selected scope (or explicit refresh), never on a plain re-render.
  # Keep the request key after completion as the latch for that scope.
  defp maybe_read_registry(
         %{assigns: %{registry_scope: {_node_id, node, _selection}, registry_request: nil}} =
           socket
       ) do
    if connected?(socket) do
      request = {:workbench_registry, make_ref()}

      socket
      |> assign(:registry_request, request)
      |> start_async(request, fn ->
        SafeCall.run(fn -> NodeContext.workspace_entries(node) end)
      end)
    else
      socket
    end
  end

  defp maybe_read_registry(socket), do: socket

  defp async_entries({:ok, {:ok, entries}}) when is_list(entries), do: entries
  defp async_entries(_result), do: []

  defp detection_path(selection, entries) do
    cond do
      DraftScope.point?(selection) ->
        entries |> Workspace.entry(selection) |> Workspace.primary_path()

      is_binary(selection) ->
        selection

      true ->
        nil
    end
  end
end
