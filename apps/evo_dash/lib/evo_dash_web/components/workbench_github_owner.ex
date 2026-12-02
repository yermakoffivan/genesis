defmodule EvoDashWeb.WorkbenchGitHubOwner do
  @moduledoc """
  Routed-page adapter for `WorkbenchGitHub`. Only a page with a confirmed
  Git checkout can resolve an upstream; for a workspace, detection runs in
  its primary member. The detached shell never mounts an owner.
  """

  use EvoDashWeb, :live_component

  alias EvoDash.{NodeContext, SafeCall}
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
    scope_pending?: false,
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
     |> assign(
       scope: nil,
       lookup: nil,
       detection_path: nil,
       refresh: false,
       refresh_pending?: false
     )}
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

    selection =
      WorkbenchTopBar.resolve_selection(
        socket.assigns.active_project_path,
        socket.assigns.project,
        nil,
        node_id
      )

    checkout = DraftScope.path(socket.assigns.git_project)
    pending? = usable? and socket.assigns.scope_pending? and is_nil(socket.assigns.git_project)
    previous = socket.assigns.scope

    scope =
      cond do
        usable? and checkout ->
          {node_id, current_node, selection || checkout, checkout}

        pending? ->
          # Hold the former scope in reserve, not as a selection for the new task.
          # Only the same node with no conflicting explicit selection can reuse it.
          case previous do
            {^node_id, ^current_node, prior_selection, _checkout}
            when is_nil(selection) or selection == prior_selection ->
              previous

            _ ->
              nil
          end

        true ->
          nil
      end

    refresh? =
      assigns[:refresh] == true or (scope == previous and socket.assigns.refresh_pending?)

    {_, _, selection, checkout} = scope || {nil, nil, nil, nil}

    socket =
      assign(socket,
        scope: scope,
        selection: selection,
        checkout: checkout,
        checkout_pending?: pending?,
        gate_active?: gate_active?,
        refresh: refresh? and not pending? and not DraftScope.workspace_point?(selection),
        refresh_pending?: refresh? and pending? and not is_nil(scope)
      )

    {:ok,
     cond do
       is_nil(scope) ->
         socket |> cancel_lookup() |> assign(:detection_path, nil)

       not pending? and scope != previous ->
         socket |> assign(:detection_path, nil) |> resolve_path(current_node, selection, checkout)

       not pending? and refresh? ->
         # Refresh the workspace lookup without bouncing through nil. Only a
         # changed result invalidates the already-confirmed primary checkout.
         resolve_path(socket, current_node, selection, checkout)

       true ->
         socket
     end}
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
        git_project={@checkout}
        scope_pending?={@checkout_pending?}
        detection_pending?={not is_nil(@lookup)}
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

  defp resolve_path(socket, current_node, selection, checkout) do
    socket = cancel_lookup(socket)

    cond do
      DraftScope.workspace_point?(selection) and connected?(socket) ->
        # The sidebar's cached roster can contain an old primary for this same
        # workspace. Only an authoritative read may start GitHub detection.
        lookup = {:workbench_workspace_path, make_ref()}

        socket
        |> assign(:lookup, lookup)
        |> start_async(lookup, fn ->
          SafeCall.run(fn ->
            workspace =
              current_node |> NodeContext.workspace_entries() |> Workspace.entry(selection)

            # The pane may represent a non-primary member, but not an unrelated
            # checkout paired with a stale workspace selection.
            if Enum.any?(
                 Workspace.resolved_members(workspace),
                 &(Workspace.member_path(&1) == checkout)
               ) do
              workspace |> Workspace.primary_path() |> DraftScope.path()
            end
          end)
        end)

      selection == checkout ->
        assign(socket, :detection_path, checkout)

      true ->
        socket
    end
  end

  defp cancel_lookup(%{assigns: %{lookup: nil}} = socket), do: socket

  defp cancel_lookup(socket) do
    socket |> cancel_async(socket.assigns.lookup) |> assign(:lookup, nil)
  end
end
