defmodule EvoDashWeb.ProjectsLive.PhysicalPath do
  @moduledoc """
  The Projects page's async read of the active workspace's PHYSICAL PATH.

  A VCT point (`vct:///projects/<name>`, `vct:///workspaces/<slug>`) is a
  location NAME; its bytes live at `<data_dir>/vct/<segments>`, which only the
  core may compute (`EvoDash.NodeContext.physical_path/2` →
  `EvoGit.VCT.physical_path/1`). This module never joins `data_dir` itself.

  ## Contract

    * `active_point/1` reads the page's active selection — the link point the
      activated workspace carries, else (a frame later, once the VCT registry
      lands) the point the loaded workspace list records for that path. It is
      PURE over in-memory assigns: no VCT/RPC call, no File read. nil means
      "no point" (an unlinked project, an older remote node, no selection).
    * `maybe_spawn/1` starts ONE read in `EvoDash.TaskSupervisor` through
      `EvoDash.SafeCall.start/4` with the tag
      `{:physical_path_loaded, seq, node, point}` (delivered NESTED as
      `{{:physical_path_loaded, …}, result}`), bumping the monotonic
      `:physical_path_seq`. A repeat for the same `{node, point}` — already
      loaded or in flight — is a no-op, so there is no polling: one read per
      activated workspace, plus a re-read only when the active workspace changes.
    * A selection without a point clears the cached value and invalidates a
      pending read by bumping the seq. The result is accepted only for the
      CURRENT seq, the viewed node AND the currently active point, so a node
      switch or a project change drops a late answer instead of applying it to
      the wrong selection.
    * Failure degrades to rendering NOTHING (`:physical_path` stays nil, no
      placeholder): the caller renders the physical-path row only when this
      assign is a binary.

  The read body is the CALLER-side `NodeContext.physical_path/2`, which already
  resolves the local in-BEAM VCT or the remote `call_remote` transport; this
  module adds no transport of its own.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1]

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.ProjectFlow

  @doc """
  The VCT point of the page's active selection, or nil.

  Prefers the activated project's own `:point`; falls back to the point the
  already-loaded VCT project registry records for `active_project_path` (the
  first `handle_params` run activates a URL project before that registry has
  landed). A workspace selection carries its own point as its execution path.
  """
  @spec active_point(map()) :: String.t() | nil
  def active_point(assigns) when is_map(assigns) do
    case Map.get(assigns, :active_project) do
      %{point: point} when is_binary(point) and point != "" ->
        point

      _ ->
        fallback_point(assigns)
    end
  end

  def active_point(_assigns), do: nil

  defp fallback_point(assigns) do
    path = Map.get(assigns, :active_project_path)

    cond do
      not is_binary(path) or path == "" -> nil
      DraftScope.point?(path) -> path
      true -> ProjectFlow.link_point_for(Map.get(assigns, :projects) || [], path)
    end
  end

  @doc """
  Spawns the off-process physical-path read for the current selection.

  A no-op when this socket is not connected, when the `{node, point}` key is
  already loaded/in flight, or (after clearing the cached value) when the
  selection has no point.
  """
  @spec maybe_spawn(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def maybe_spawn(socket) do
    assigns = socket.assigns
    point = active_point(assigns)
    node = Map.get(assigns, :current_node) || node()
    key = if is_binary(point), do: {node, point}

    cond do
      not connected?(socket) ->
        socket

      is_nil(key) ->
        clear(socket)

      Map.get(assigns, :physical_path_for) == key ->
        socket

      true ->
        spawn_read(socket, key, node, point)
    end
  end

  defp spawn_read(socket, key, node, point) do
    seq = next_seq(socket.assigns)

    socket =
      assign(socket,
        physical_path_seq: seq,
        physical_path_for: key,
        physical_path: nil
      )

    case SafeCall.start(self(), {:physical_path_loaded, seq, node, point}, fn ->
           NodeContext.physical_path(node, point)
         end) do
      {:ok, _pid} ->
        socket

      {:error, _reason} ->
        # The read never started, so no result will arrive: leave the key
        # unmarked so the next activation can retry instead of wedging.
        assign(socket, :physical_path_for, nil)
    end
  end

  defp clear(socket) do
    assigns = socket.assigns

    if is_nil(Map.get(assigns, :physical_path)) and
         is_nil(Map.get(assigns, :physical_path_for)) do
      socket
    else
      assign(socket,
        physical_path: nil,
        physical_path_for: nil,
        physical_path_seq: next_seq(assigns)
      )
    end
  end

  defp next_seq(assigns), do: (Map.get(assigns, :physical_path_seq) || 0) + 1

  @doc """
  Applies a `{:physical_path_loaded, seq, node, point}` result.

  Accepts it only for the current seq, the viewed node AND the active point;
  any other answer is a stale read and is dropped. Any failure (an `{:error,
  _}` answer, a transport error or an exited call) degrades to no physical
  path — never a placeholder.
  """
  @spec handle_result(Phoenix.LiveView.Socket.t(), term(), term(), term(), term()) ::
          Phoenix.LiveView.Socket.t()
  def handle_result(socket, seq, node, point, result) do
    assigns = socket.assigns

    if seq == Map.get(assigns, :physical_path_seq) and
         node == (Map.get(assigns, :current_node) || node()) and
         point == active_point(assigns) do
      case result do
        {:ok, {:ok, path}} when is_binary(path) and path != "" ->
          assign(socket, :physical_path, path)

        _ ->
          assign(socket, :physical_path, nil)
      end
    else
      socket
    end
  end
end
