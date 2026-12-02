defmodule EvoDashWeb.WorkbenchShell do
  @moduledoc """
  Persistent chrome for the workbench's independent LiveView root.

  The routed page owns node and sidebar state. A browser scope token can ask
  to bind, but only the page can confirm the binding on the same transport.
  """

  # The standard :live_view role would install the routed page's hooks again.
  use Phoenix.LiveView, layout: false
  on_mount(EvoDashWeb.LiveHooks.SetLocale)

  alias EvoDashWeb.{Layouts, WorkbenchComponent}
  alias EvoDashWeb.WorkbenchShell.Scope

  @projection_keys [
    :remote_targets,
    :connection_statuses,
    :session_list,
    :session_list_loading,
    :session_list_error,
    :running_tasks,
    :pending_tasks,
    :config_status,
    :update_status
  ]

  @impl true
  def mount(_params, session, socket) do
    route_scope = Scope.route_scope(session["route_scope"])

    chrome =
      if connected?(socket),
        do: route_scope,
        else: Map.merge(route_scope, Scope.take_rendered_tasks(route_scope))

    # Phoenix uses the mounted socket id for Plug.Conn-rendered roots;
    # live_render's :id option only applies to nested LiveViews.
    {:ok,
     assign(%{socket | id: "workbench-shell"},
       desktop?: EvoDash.UpdateStatus.desktop?(),
       os: EvoGit.Platform.os(),
       chrome: chrome,
       active_binding: nil,
       pending_binding: nil
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.workbench_chrome {@chrome} desktop?={@desktop?} os={@os} />
    """
  end

  @impl true
  def handle_event("workbench_scope", %{"token" => token}, socket) do
    with transport when is_pid(transport) <- socket.transport_pid,
         {:ok, page_pid, revision, route_scope} <- Scope.verify(token, transport),
         true <- newer?(revision, socket.assigns.active_binding),
         true <- newer?(revision, socket.assigns.pending_binding) do
      binding = {transport, make_ref()}
      send(page_pid, {:workbench_shell_subscribe, self(), binding, route_scope})
      {:noreply, assign(socket, :pending_binding, {revision, binding, route_scope})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("workbench_scope", _payload, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:workbench_shell_projection, binding, projected},
        %{assigns: %{pending_binding: {_revision, binding, route_scope} = candidate}} = socket
      )
      when is_map(projected) do
    # Only the page, after checking transport and scope, learns this reply ref.
    socket = assign(socket, active_binding: candidate, pending_binding: nil)
    {:noreply, assign_projection(socket, route_scope, projected)}
  end

  def handle_info(
        {:workbench_shell_projection, binding, projected},
        %{assigns: %{active_binding: {_revision, binding, route_scope}}} = socket
      )
      when is_map(projected) do
    {:noreply, assign_projection(socket, route_scope, projected)}
  end

  def handle_info(
        {:workbench_shell_registry_refresh, binding, publisher},
        %{assigns: %{active_binding: {_revision, binding, _scope}, chrome: chrome}} = socket
      )
      when is_atom(publisher) and not is_nil(publisher) do
    # The recents roster spans all visible hosts, not just the routed page's node.
    hosts =
      WorkbenchComponent.hosts(
        chrome[:remote_targets] || [],
        chrome[:connection_statuses] || %{}
      )

    if Enum.any?(hosts, &(&1.node == publisher)) do
      send_update(WorkbenchComponent, id: "workbench-projects", refresh: true)
    end

    {:noreply, socket}
  end

  def handle_info(
        {:workbench_shell_scope_rejected, binding},
        %{assigns: %{pending_binding: {_revision, binding, _scope}}} = socket
      ) do
    {:noreply, assign(socket, :pending_binding, nil)}
  end

  def handle_info({:workbench_shell_scope_rejected, _binding}, socket), do: {:noreply, socket}

  def handle_info({:workbench_shell_projection, _binding, _projected}, socket),
    do: {:noreply, socket}

  def handle_info({:workbench_shell_registry_refresh, _binding, _node}, socket),
    do: {:noreply, socket}

  defp assign_projection(socket, route_scope, projected) do
    assign(socket, :chrome, Map.merge(Map.take(projected, @projection_keys), route_scope))
  end

  defp newer?(_revision, nil), do: true
  defp newer?(revision, {previous, _binding, _scope}), do: revision > previous
end
