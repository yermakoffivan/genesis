defmodule EvoDashWeb.WorkbenchGitHubOwner do
  @moduledoc """
  Routed-page adapter for `WorkbenchGitHub`. Resolves the page's selected
  workspace to its primary checkout; the detached shell never mounts an owner.
  """

  use EvoDashWeb, :live_component

  alias EvoDash.{NodeContext, SafeCall, WorkbenchSidebarCache}
  alias EvoDashWeb.{DraftScope, RemoteGateComponents, WorkbenchGitHub, WorkbenchTopBar}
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

  @doc "Refreshes the routed page's GitHub context after a matching VCT update."
  def refresh, do: send_update(__MODULE__, id: @id, refresh: true)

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

    gate_active? =
      RemoteGateComponents.gate_active?(%{
        current_node_id: node_id,
        remote_status: Map.get(statuses || %{}, node_id)
      })

    usable? =
      GitHub.usable_node?(%{
        current_node_id: node_id,
        current_node: current_node,
        gate_active?: gate_active?
      })

    selection = if usable?, do: resolve_selection(socket)
    scope = {node_id, current_node, selection, socket.assigns.git_project, usable?}
    refresh? = Map.get(assigns, :refresh) == true
    resolve? = refresh? or scope != socket.assigns.scope

    socket =
      assign(socket,
        scope: scope,
        selection: selection,
        gate_active?: gate_active?,
        refresh: refresh? and not DraftScope.point?(selection)
      )

    {:ok, if(resolve?, do: resolve_path(socket, current_node, selection), else: socket)}
  end

  @impl true
  def handle_async({:workbench_workspace_path, _ref} = lookup, result, socket) do
    if socket.assigns.lookup == lookup do
      path =
        case result do
          {:ok, {:ok, path}} -> path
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
    <div id={@id} class="contents">
      <.live_component
        module={WorkbenchGitHub}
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

  defp resolve_selection(socket) do
    %{node_id: node_id, current_node: current_node} = socket.assigns

    explicit =
      WorkbenchTopBar.resolve_selection(
        socket.assigns.active_project_path,
        socket.assigns.project,
        nil,
        node_id
      ) || socket.assigns.git_project

    if is_binary(explicit) and explicit != "" do
      WorkbenchSidebarCache.put(socket, :active_project, {node_id, current_node, explicit})
      explicit
    else
      case WorkbenchSidebarCache.get(socket, :active_project) do
        {^node_id, ^current_node, selection} when is_binary(selection) and selection != "" ->
          selection

        _ ->
          nil
      end
    end
  end

  defp resolve_path(socket, current_node, selection) do
    socket = socket |> cancel_lookup() |> assign(:detection_path, nil)

    cond do
      DraftScope.workspace_point?(selection) and connected?(socket) ->
        # The sidebar's cached roster can contain an old primary for this same
        # workspace. Only an authoritative read may start GitHub detection.
        lookup = {:workbench_workspace_path, make_ref()}

        socket
        |> assign(:lookup, lookup)
        |> start_async(lookup, fn ->
          SafeCall.run(fn ->
            path =
              current_node
              |> NodeContext.workspace_entries()
              |> Workspace.entry(selection)
              |> Workspace.primary_path()

            unless DraftScope.point?(path), do: path
          end)
        end)

      is_binary(selection) and not DraftScope.point?(selection) ->
        assign(socket, :detection_path, selection)

      true ->
        socket
    end
  end

  defp cancel_lookup(%{assigns: %{lookup: nil}} = socket), do: socket

  defp cancel_lookup(socket) do
    socket |> cancel_async(socket.assigns.lookup) |> assign(:lookup, nil)
  end
end
