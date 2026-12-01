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

  ## A workspace run is never pausable

  A task admitted on a workspace point (`vct:///workspaces/<slug>`) is a
  multi-repo workspace run, which this version cannot freeze, so BOTH pause
  entry points refuse it here: no confirmation modal, no core call and no
  `:action_busy` marker. The core answers `{:error, :not_pausable}` anyway;
  this keeps the operator from ever opening a confirmation that cannot
  succeed. `EvoDashWeb.TasksLive` keeps the thin `handle_event/3` entry points.
  """

  use Gettext, backend: EvoDashWeb.Gettext
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.WorkspaceFacts

  @doc """
  Opens the pause confirmation modal for `task_id` — every OTHER confirmation
  modal is closed, so exactly one is ever open — or flashes the
  not-pausable refusal instead.
  """
  @spec open_modal(Phoenix.LiveView.Socket.t(), term()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_modal(socket, task_id) do
    if refuse_pause?(socket, task_id) do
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
  Defensive twin of `open_modal/2`: an id that resolves to a row the page knows
  cannot be frozen (a row that became a workspace run while its modal was
  open) closes the modal, flashes the same refusal and never calls
  `NodeContext.pause_task/2`.
  """
  @spec confirm(Phoenix.LiveView.Socket.t()) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def confirm(socket) do
    case socket.assigns[:confirm_pause_task_id] do
      nil ->
        # Modal was never opened (or already closed) — no-op.
        {:noreply, socket}

      task_id ->
        if refuse_pause?(socket, task_id) do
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

  # True when `task_id` names a row on this page that cannot be frozen (see
  # `EvoDashWeb.WorkspaceFacts.pausable?/1`): a workspace run, or a legacy
  # task created on a workspace point by an older build. Tolerant id compare —
  # the page's rows carry the stored id and an event carries its string form —
  # and FALSE for an id that is not on the current page, so no unrelated pause
  # is ever refused.
  defp refuse_pause?(socket, task_id) do
    case Map.get(socket.assigns, :tasks) do
      tasks when is_list(tasks) ->
        Enum.any?(tasks, fn
          task when is_map(task) ->
            id = Map.get(task, :id)

            not is_nil(id) and to_string(id) == to_string(task_id) and
              not WorkspaceFacts.pausable?(task)

          _task ->
            false
        end)

      _tasks ->
        false
    end
  end

  # The ONE refusal line for a pause the page declines (no core call), because
  # a workspace run cannot be frozen in this version.
  # zh_CN: 工作区任务（跨多个仓库的工作区运行）与交互式会话不支持暂停
  defp refusal,
    do:
      gettext(
        "This task can't be paused — workspace runs and interactive sessions are not pausable."
      )
end
