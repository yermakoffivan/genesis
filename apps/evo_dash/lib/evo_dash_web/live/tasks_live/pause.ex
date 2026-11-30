defmodule EvoDashWeb.TasksLive.Pause do
  @moduledoc """
  The pause/resume actions of the Tasks page.

  A pause FREEZES the task's whole agent tree — every agent is stopped at its
  current position (in-flight tool batches get a bounded quiesce budget to
  finish) — so the core call can take a while and must NEVER block the LiveView:
  it runs in a supervised `EvoDash.SafeCall` task and the outcome lands as
  `{{:pause_result, task_id}, result}`. Resuming thaws that tree in place and
  needs NO confirmation (the card's control posts here directly), landing as
  `{{:resume_result, task_id}, result}`.

  ## A VCT virtual node is never pausable

  A task started on a workspace point (`vct:///workspaces/<slug>`) owns no
  branch to freeze, so BOTH pause entry points refuse it here: no confirmation
  modal, no core call and no `:action_busy` marker. The core would answer
  `{:error, :not_pausable}` anyway; this keeps the operator from ever opening a
  confirmation that cannot succeed. `EvoDashWeb.TasksLive` keeps the thin
  `handle_event/3` entry points.
  """

  use Gettext, backend: EvoDashWeb.Gettext
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.VirtualNodeFacts

  @doc """
  Opens the pause confirmation modal for `task_id` — every OTHER confirmation
  modal is closed, so exactly one is ever open — or flashes the VCT
  virtual-node refusal instead.
  """
  @spec open_modal(Phoenix.LiveView.Socket.t(), term()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_modal(socket, task_id) do
    if virtual_node_task?(socket, task_id) do
      {:noreply, put_flash(socket, :error, refusal())}
    else
      {:noreply,
       socket
       |> assign(:confirm_pause_task_id, task_id)
       |> assign(:confirm_cancel_task_id, nil)
       |> assign(:confirm_force_kill_task_id, nil)
       |> assign(:confirm_close_session_task_id, nil)}
    end
  end

  @doc "Closes the pause confirmation modal."
  @spec close_modal(Phoenix.LiveView.Socket.t()) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def close_modal(socket), do: {:noreply, assign(socket, :confirm_pause_task_id, nil)}

  @doc """
  Confirms the pause: ASYNC under `EvoDash.SafeCall` so an exit becomes a value.

  The modal is closed, the card collapsed and the busy marker set immediately.
  Defensive twin of `open_modal/2`: an id that resolves to a virtual-node row (a
  row that became virtual while its modal was open) closes the modal, flashes
  the same refusal and never calls `NodeContext.pause_task/2`.
  """
  @spec confirm(Phoenix.LiveView.Socket.t()) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def confirm(socket) do
    case socket.assigns[:confirm_pause_task_id] do
      nil ->
        # Modal was never opened (or already closed) — no-op.
        {:noreply, socket}

      task_id ->
        if virtual_node_task?(socket, task_id) do
          {:noreply,
           socket
           |> assign(:confirm_pause_task_id, nil)
           |> put_flash(:error, refusal())}
        else
          node = socket.assigns.current_node

          SafeCall.start(self(), {:pause_result, task_id}, fn ->
            NodeContext.pause_task(node, task_id)
          end)

          {:noreply,
           socket
           |> assign(:confirm_pause_task_id, nil)
           |> assign(:expanded_task_ids, MapSet.delete(socket.assigns.expanded_task_ids, task_id))
           |> assign(
             :action_busy,
             Map.put(socket.assigns.action_busy, to_string(task_id), :pause)
           )}
        end
    end
  end

  @doc """
  Resumes the paused task: ASYNC for the same reason (the re-enqueue admits the
  task and spawns its wrapper). An unavailable node or task id is a silent
  no-op.
  """
  @spec resume(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def resume(socket, task_id) do
    case socket.assigns.current_node do
      nil ->
        {:noreply, socket}

      node ->
        SafeCall.start(self(), {:resume_result, task_id}, fn ->
          NodeContext.resume_task(node, task_id)
        end)

        {:noreply,
         socket
         |> assign(:expanded_task_ids, MapSet.delete(socket.assigns.expanded_task_ids, task_id))
         |> assign(:action_busy, Map.put(socket.assigns.action_busy, to_string(task_id), :resume))}
    end
  end

  # True when `task_id` names a row on this page that is a VCT VIRTUAL-NODE task
  # (see `EvoDashWeb.VirtualNodeFacts`). Tolerant id compare — the page's rows
  # carry the stored id and an event carries its string form — and FALSE for an
  # id that is not on the current page, so no unrelated pause is ever refused.
  defp virtual_node_task?(socket, task_id) do
    case Map.get(socket.assigns, :tasks) do
      tasks when is_list(tasks) ->
        Enum.any?(tasks, fn
          task when is_map(task) ->
            id = Map.get(task, :id)

            not is_nil(id) and to_string(id) == to_string(task_id) and
              VirtualNodeFacts.virtual_node?(task)

          _task ->
            false
        end)

      _tasks ->
        false
    end
  end

  # The ONE refusal line for a pause on a VCT virtual node: the page declines it
  # (no core call), because a workspace point has no branch to freeze.
  # zh_CN: 虚拟节点任务在工作区点上运行，没有可冻结的分支，因此不可暂停
  defp refusal,
    do:
      gettext(
        "This task runs on a VCT virtual node, which has no branch to freeze — it can't be paused."
      )
end
