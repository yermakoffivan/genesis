defmodule EvoDashWeb.LiveHooks.WorkbenchPage do
  @moduledoc """
  Bridges page-owned sidebar assigns and VCT notifications to the independent
  workbench shell without loading data or changing page assigns.

  The GitHub owner refreshes for the page's current node only; the bound shell
  receives VCT broadcasts for any node and filters them against its visible hosts.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, put_private: 3]

  alias EvoDashWeb.{ProjectsLive, WorkbenchGitHubOwner}
  alias EvoDashWeb.LiveHooks.NodeAware
  alias EvoDashWeb.WorkbenchShell.Scope, as: WorkbenchShellScope

  @private_key :workbench_page_projection
  @sidebar_keys [
    :current_node_id,
    :remote_targets,
    :connection_statuses,
    :running_tasks,
    :pending_tasks,
    :current_session_id,
    :session_list,
    :session_list_loading,
    :session_list_error,
    :config_status,
    :update_status,
    :desktop?,
    :os
  ]

  def on_mount(:default, _params, _session, socket) do
    :ok = WorkbenchShellScope.begin(socket.transport_pid)

    if connected?(socket) do
      # ProjectsLive subscribes in its own mount; avoid duplicate delivery there.
      if socket.view != ProjectsLive do
        :ok = Phoenix.PubSub.subscribe(EvoGit.PubSub, "vct")
      end

      {:cont,
       socket
       |> attach_hook(:workbench_page, :handle_info, &handle_info/2)
       |> attach_hook(:workbench_page, :after_render, &after_render/1)}
    else
      {:cont, socket}
    end
  end

  # Send the initial projection even when the handshake causes no render.
  defp handle_info(
         {:workbench_shell_subscribe, shell_pid, {transport_pid, ref} = binding, route_scope},
         socket
       )
       when is_pid(shell_pid) and is_pid(transport_pid) and is_reference(ref) and
              transport_pid == socket.transport_pid do
    if WorkbenchShellScope.current?(route_scope) do
      {:halt, project_to_shell(socket, shell_pid, binding, route_scope)}
    else
      send(shell_pid, {:workbench_shell_scope_rejected, binding})
      {:halt, socket}
    end
  end

  defp handle_info(message, socket)
       when is_tuple(message) and tuple_size(message) > 0 and
              elem(message, 0) == :workbench_shell_subscribe,
       do: {:halt, socket}

  defp handle_info({:vct_updated, node}, socket) do
    if is_atom(node) do
      if NodeAware.event_from_current_node?(socket.assigns, node) do
        WorkbenchGitHubOwner.refresh()
      end

      # The shell can show registry rows for hosts other than the page's node.
      case checked_binding(socket) do
        {shell_pid, binding, _route_scope} ->
          send(shell_pid, {:workbench_shell_registry_refresh, binding, node})

        _ ->
          :ok
      end
    end

    # ProjectsLive still handles the broadcast for its own registry data.
    if socket.view == ProjectsLive, do: {:cont, socket}, else: {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp after_render(socket) do
    case checked_binding(socket) do
      {shell_pid, binding, route_scope} ->
        project_to_shell(socket, shell_pid, binding, route_scope)

      :stale ->
        put_private(socket, @private_key, nil)

      nil ->
        socket
    end
  end

  defp checked_binding(socket) do
    case socket.private[@private_key] do
      {shell_pid, binding, route_scope, _projection} ->
        if WorkbenchShellScope.current?(route_scope),
          do: {shell_pid, binding, route_scope},
          else: :stale

      nil ->
        nil
    end
  end

  defp project_to_shell(socket, shell_pid, binding, route_scope) do
    projection = Map.take(socket.assigns, @sidebar_keys)
    snapshot = {shell_pid, binding, route_scope, projection}

    if socket.private[@private_key] === snapshot do
      socket
    else
      send(shell_pid, {:workbench_shell_projection, binding, projection})
      put_private(socket, @private_key, snapshot)
    end
  end
end
