defmodule EvoDashWeb.LiveHooks.WorkbenchPage do
  @moduledoc """
  Bridges page-owned sidebar assigns and VCT notifications to the independent
  workbench shell without loading data or changing page assigns.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, put_private: 3]

  alias EvoDashWeb.LiveHooks.NodeAware
  alias EvoDashWeb.ProjectsLive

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
    if connected?(socket) do
      {:cont,
       socket
       |> attach_hook(:workbench_page, :handle_info, &handle_info/2)
       |> attach_hook(:workbench_page, :after_render, &after_render/1)}
    else
      {:cont, socket}
    end
  end

  # The shell owns route scope; the page only validates the binding and
  # sends the initial projection even when this message causes no render.
  defp handle_info(
         {:workbench_shell_subscribe, shell_pid, {transport_pid, ref} = binding, _route_scope},
         socket
       )
       when is_pid(shell_pid) and is_pid(transport_pid) and is_reference(ref) and
              transport_pid == socket.transport_pid do
    # ProjectsLive already subscribes at mount. PubSub allows duplicate
    # subscriptions, so other pages subscribe only on their first binding.
    if is_nil(socket.private[@private_key]) and socket.view != ProjectsLive do
      :ok = Phoenix.PubSub.subscribe(EvoGit.PubSub, "vct")
    end

    {:halt, project_to_shell(socket, shell_pid, binding)}
  end

  defp handle_info(message, socket)
       when is_tuple(message) and tuple_size(message) > 0 and
              elem(message, 0) == :workbench_shell_subscribe,
       do: {:halt, socket}

  defp handle_info({:vct_updated, node}, socket) do
    case socket.private[@private_key] do
      {shell_pid, binding, _projection} when is_atom(node) ->
        if NodeAware.event_from_current_node?(socket.assigns, node) do
          send(shell_pid, {:workbench_shell_registry_refresh, binding, node})
        end

      _ ->
        :ok
    end

    # ProjectsLive still handles the broadcast itself; other pages have no
    # VCT handler and only receive it for the shell.
    if socket.view == ProjectsLive, do: {:cont, socket}, else: {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp after_render(socket) do
    case socket.private[@private_key] do
      {shell_pid, binding, _projection} -> project_to_shell(socket, shell_pid, binding)
      nil -> socket
    end
  end

  defp project_to_shell(socket, shell_pid, binding) do
    projection = Map.take(socket.assigns, @sidebar_keys)
    snapshot = {shell_pid, binding, projection}

    if socket.private[@private_key] === snapshot do
      socket
    else
      send(shell_pid, {:workbench_shell_projection, binding, projection})
      put_private(socket, @private_key, snapshot)
    end
  end
end
