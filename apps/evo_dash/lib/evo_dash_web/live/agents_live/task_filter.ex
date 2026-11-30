defmodule EvoDashWeb.AgentsLive.TaskFilter do
  @moduledoc "Owns the node-scoped, bounded Recent Tasks chooser, independent of the agent roster."

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_patch: 2]

  alias EvoDash.{NodeContext, SafeCall, Seam}
  alias EvoDashWeb.AgentsLive.Scope
  alias EvoDashWeb.Helpers
  alias EvoGit.AgentScheduler.RemoteAPI

  @limit 25
  @objective_bytes 96

  @doc "Load once per available node context; task/agent URL changes reuse the same choices."
  def start(socket) do
    socket = sync(socket)
    state = socket.assigns.task_filter

    if connected?(socket) and not is_nil(state.scope) and state.status == :idle,
      do: spawn_load(socket, state),
      else: socket
  end

  @doc "Clear choices and invalidate outstanding receipts on node or availability changes."
  def sync(socket) do
    state = socket.assigns[:task_filter] || new(nil, 0)
    scope = scope(socket.assigns)
    if state.scope == scope, do: put(socket, state), else: put(socket, new(scope, state.seq + 1))
  end

  @doc "Remember a task broadcast until the sidebar's existing debounce fires."
  def mark_changed(socket) do
    socket = sync(socket)
    state = socket.assigns.task_filter
    put(socket, %{state | dirty: true})
  end

  @doc "Refresh after a node-owned task broadcast, coalescing with any current read."
  def reload_changed(socket) do
    state = socket.assigns[:task_filter]

    case state do
      %{dirty: true, status: :loading} -> put(socket, %{state | dirty: false, queued: true})
      %{dirty: true} -> refresh(socket)
      _ -> socket
    end
  end

  @doc "Explicit retry of a failed choices read, independent of Retry agents."
  def retry(socket) do
    if presentation(socket.assigns).status == :error,
      do: {:noreply, refresh(socket)},
      else: {:noreply, socket}
  end

  def loaded(socket, scope, seq, result) do
    case socket.assigns[:task_filter] do
      %{scope: ^scope, seq: ^seq, status: :loading} = state when not is_nil(scope) ->
        if scope == scope(socket.assigns) do
          socket = put(socket, apply_result(state, result))
          {:noreply, if(state.queued, do: refresh(socket), else: socket)}
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def select(socket, %{"task" => value}) when is_binary(value) do
    view = presentation(socket.assigns)
    task_id = Scope.task_id(value)

    if not view.disabled? and task_id != view.selected_id and
         (value == "" or Enum.any?(view.choices, &(&1.id == task_id))) do
      {:noreply, push_patch(socket, to: Scope.path(task_id, socket.assigns[:current_node_id]))}
    else
      {:noreply, socket}
    end
  end

  def select(socket, _params), do: {:noreply, socket}

  @doc "Pure presentation; the URL owns selection, not the recent-task page."
  def presentation(assigns) do
    node_scope = scope(assigns)
    state = assigns[:task_filter] || new(node_scope, 0)
    state = if state.scope == node_scope, do: state, else: new(node_scope, state.seq)
    id = assigns[:task_scope_id]

    current = Enum.find(state.choices, &(&1.id == id))

    fallback =
      case {id, current, assigns[:scoped_task]} do
        {nil, _, _} -> nil
        {_, %{}, _} -> nil
        {id, nil, %{id: id} = task} when not is_nil(node_scope) -> project(task)
        {id, nil, _} -> %{id: id, label: id}
      end

    %{
      selected_id: id,
      fallback: fallback,
      choices: state.choices,
      disabled?: is_nil(node_scope),
      status: if(is_nil(node_scope), do: :unavailable, else: state.status)
    }
  end

  defp new(scope, seq),
    do: %{scope: scope, seq: seq, choices: [], status: :idle, dirty: false, queued: false}

  defp scope(assigns) do
    {target, beam, _task} = Scope.identity(assigns)
    if is_atom(beam) and not is_nil(beam) and Scope.available?(assigns), do: {target, beam}
  end

  defp put(socket, state), do: assign(socket, :task_filter, state)

  defp refresh(socket) do
    socket = sync(socket)
    state = socket.assigns.task_filter

    if connected?(socket) and not is_nil(state.scope) and state.status != :loading,
      do: spawn_load(socket, state),
      else: socket
  end

  defp spawn_load(socket, %{scope: {_target, beam}} = state) do
    state = %{state | seq: state.seq + 1, status: :loading, dirty: false, queued: false}
    tag = {:agents_task_choices_loaded, state.scope, state.seq}

    case SafeCall.start(self(), tag, fn -> fetch(beam) end) do
      {:ok, _pid} -> put(socket, state)
      {:error, _reason} -> put(socket, %{state | status: :error})
    end
  end

  defp apply_result(state, {:ok, {:ok, choices}}),
    do: %{state | choices: choices, status: :ready}

  defp apply_result(state, _result), do: %{state | status: :error}

  defp fetch(beam) do
    runner = Seam.get(:agents_task_choices_runner, &default_fetch/2)

    case runner.(beam, limit: @limit, offset: 0) do
      {:ok, %{rows: rows}} when is_list(rows) -> {:ok, project_rows(rows)}
      %{rows: rows} when is_list(rows) -> {:ok, project_rows(rows)}
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_task_choices}
    end
  end

  defp default_fetch(beam, opts),
    do: NodeContext.call_remote(beam, RemoteAPI, :select_tasks_page, [opts])

  defp project_rows(rows) do
    rows
    |> Enum.take(@limit)
    |> Enum.flat_map(fn
      %{id: id} = row when is_binary(id) and byte_size(id) > 0 -> [project(row)]
      _ -> []
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp project(%{id: id} = row) do
    opts = Map.get(row, :opts) || []
    objective = opts[:objective] || opts[:prompt] || row[:objective]
    %{text: prefix, truncated?: truncated?} = Helpers.blob_preview(objective, @objective_bytes)

    label =
      if String.valid?(prefix) do
        case prefix |> String.replace(~r/\s+/u, " ") |> String.trim() do
          "" -> id
          text -> text <> if(truncated?, do: "… — ", else: " — ") <> id
        end
      else
        id
      end

    %{id: id, label: label}
  end
end
