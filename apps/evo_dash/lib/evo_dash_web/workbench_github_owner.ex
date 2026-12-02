defmodule EvoDashWeb.WorkbenchGitHubOwner do
  @moduledoc """
  Layout adapter for the workbench's sole GitHub modal. Resolves the selection
  and its detection path without moving `WorkbenchGitHub` out of the routed
  LiveView that owns the Git pane and handles issue-fix navigation.
  """

  use EvoDashWeb, :live_component

  alias EvoDash.{NodeContext, SafeCall, WorkbenchSidebarCache}
  alias EvoDashWeb.{DraftScope, RemoteGateComponents, WorkbenchTopBar}
  alias EvoDashWeb.ProjectsLive.{GitHub, Workspace}

  @id "workbench-github-owner-adapter"
  @inputs [
    project: nil,
    active_project_path: nil,
    node_id: nil,
    current_node: nil,
    targets: [],
    statuses: %{},
    git_project: nil,
    launch: %{}
  ]
  @input_keys [:id | Keyword.keys(@inputs)]

  @doc "Refreshes the GitHub owner from the routed LiveView after a matching VCT update."
  def refresh do
    send_update(__MODULE__, id: @id, refresh: true)
  end

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(@inputs)
     |> assign(scope: nil, lookup: nil, detection_path: nil, refresh: false)}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.take(assigns, @input_keys))
    %{node_id: node_id, current_node: current_node, statuses: statuses} = socket.assigns

    selection =
      WorkbenchTopBar.resolve_selection(
        socket.assigns.active_project_path,
        socket.assigns.project,
        WorkbenchSidebarCache.get(socket, :active_project),
        node_id
      )

    if is_binary(selection) and selection != "" do
      WorkbenchSidebarCache.put(socket, :active_project, {node_id, selection})
    end

    gate_active? =
      RemoteGateComponents.gate_active?(%{
        current_node_id: node_id,
        remote_status: Map.get(statuses || %{}, node_id)
      })

    scope = {node_id, current_node, selection, gate_active?}
    changed? = scope != socket.assigns.scope
    refresh? = Map.get(assigns, :refresh) == true

    socket =
      assign(socket,
        scope: scope,
        selection: selection,
        gate_active?: gate_active?,
        refresh: refresh?
      )

    socket =
      if changed? or refresh? do
        socket
        |> assign(:detection_path, nil)
        |> resolve_path(scope, refresh?)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_async({:workspace_path, _ref} = lookup, result, socket) do
    if socket.assigns.lookup == lookup do
      path =
        case result do
          {:ok, {:ok, path}} -> path
          # A failed registry read is not a repository to detect.
          _ -> nil
        end

      {:noreply, assign(socket, lookup: nil, detection_path: path, refresh: false)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%!-- Hide only the legacy inline trigger; the Git pane targets the child and the modal stays visible. --%>
    <div id={@id} class="contents [&_#workbench-github-button]:hidden!">
      <.live_component
        module={EvoDashWeb.WorkbenchGitHub}
        id="workbench-github-owner"
        project={@selection}
        active_project_path={@selection}
        git_project={@git_project}
        detection_path={@detection_path}
        current_node_id={@node_id}
        current_node={@current_node}
        targets={@targets}
        statuses={@statuses}
        gate_active?={@gate_active?}
        launch_assigns={@launch}
        refresh={@refresh}
      />
    </div>
    """
  end

  defp resolve_path(socket, {node_id, current_node, selection, gate_active?}, refresh?) do
    socket = cancel_lookup(socket)

    usable? =
      GitHub.usable_node?(%{
        current_node_id: node_id,
        current_node: current_node,
        gate_active?: gate_active?
      })

    cond do
      not usable? or not is_binary(selection) or selection == "" ->
        assign(socket, :detection_path, nil)

      DraftScope.workspace_point?(selection) ->
        resolve_workspace(socket, node_id, current_node, selection, refresh?)

      DraftScope.point?(selection) ->
        assign(socket, :detection_path, nil)

      true ->
        assign(socket, :detection_path, selection)
    end
  end

  defp resolve_workspace(socket, node_id, current_node, selection, refresh?) do
    cached = if not refresh?, do: cached_path(socket, node_id, current_node, selection)

    cond do
      is_binary(cached) ->
        assign(socket, :detection_path, cached)

      connected?(socket) ->
        lookup = {:workspace_path, make_ref()}

        socket
        |> assign(:lookup, lookup)
        |> start_async(lookup, fn ->
          SafeCall.run(fn ->
            current_node
            |> NodeContext.workspace_entries()
            |> primary_path(selection)
          end)
        end)

      true ->
        socket
    end
  end

  # Reuse only the selected host's roster and only for the same resolved node.
  # The sidebar owns the full cache entry; this lookup never replaces it.
  defp cached_path(socket, node_id, current_node, selection) do
    with {hosts, projects} when is_list(hosts) and is_map(projects) <-
           WorkbenchSidebarCache.get(socket, :project_registry),
         true <- Enum.any?(hosts, &match?(%{id: ^node_id, node: ^current_node}, &1)) do
      primary_path(Map.get(projects, node_id), selection)
    else
      _ -> nil
    end
  end

  defp primary_path(entries, selection) do
    path = entries |> Workspace.entry(selection) |> Workspace.primary_path()
    if not DraftScope.point?(path), do: path
  end

  defp cancel_lookup(%{assigns: %{lookup: nil}} = socket), do: socket

  defp cancel_lookup(socket) do
    socket |> cancel_async(socket.assigns.lookup) |> assign(:lookup, nil)
  end
end
