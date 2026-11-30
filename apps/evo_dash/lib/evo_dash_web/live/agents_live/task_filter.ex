defmodule EvoDashWeb.AgentsLive.TaskFilter do
  @moduledoc "Owns the node-scoped running task chooser."

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_patch: 2]

  alias EvoDash.{NodeContext, SafeCall, Seam}
  alias EvoDashWeb.AgentsLive.Scope
  alias EvoDashWeb.Helpers
  alias EvoGit.AgentScheduler.RemoteAPI

  @objective_bytes 96

  @doc "Load once per available node context; task/agent URL changes reuse the same choices."
  def start(socket), do: socket |> sync() |> maybe_load()

  @doc "Clear choices and invalidate outstanding receipts on node or availability changes."
  def sync(socket) do
    state = socket.assigns[:task_filter] || new(nil, 0)
    scope = scope(socket.assigns)
    if state.scope == scope, do: put(socket, state), else: put(socket, new(scope, state.seq + 1))
  end

  @doc "Evict a departing task immediately; defer a fresh read to the sidebar debounce."
  def task_changed(socket, {:task_updated, _id, nil, _node}), do: socket

  def task_changed(socket, {:task_updated, id, status, _node}),
    do: mark_changed(socket, id, status == :running)

  def task_changed(socket, {:task_deleted, id, _node}), do: mark_changed(socket, id, false)

  defp mark_changed(socket, id, running?) do
    socket = sync(socket)
    state = socket.assigns.task_filter
    choices = if running?, do: state.choices, else: Enum.reject(state.choices, &(&1.id == id))
    put(socket, %{state | choices: choices, refresh: :debouncing})
  end

  @doc "Refresh after a node-owned task broadcast, coalescing with any current read."
  def reload_changed(socket) do
    case socket.assigns[:task_filter] do
      %{refresh: :debouncing} = state -> socket |> put(%{state | refresh: :ready}) |> maybe_load()
      _ -> socket
    end
  end

  @doc "Retry a failed choices load without reloading the agent roster."
  def retry(socket) do
    socket = sync(socket)
    state = socket.assigns.task_filter

    if state.status == :error,
      do: {:noreply, socket |> put(%{state | status: :idle}) |> maybe_load()},
      else: {:noreply, socket}
  end

  def loaded(socket, scope, seq, result) do
    case socket.assigns[:task_filter] do
      %{scope: ^scope, seq: ^seq, request?: true} = state when not is_nil(scope) ->
        if scope == scope(socket.assigns) do
          state = %{state | request?: false}

          # A status change or deletion observed during this read makes its
          # snapshot obsolete. In particular, it must not resurrect an eviction.
          state = if is_nil(state.refresh), do: apply_result(state, result), else: state
          {:noreply, socket |> put(state) |> maybe_load()}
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

  @doc "Pure presentation; a URL task absent from the running choices is current-only."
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

  defp new(scope, seq) do
    %{scope: scope, seq: seq, choices: [], request?: false, status: :idle, refresh: nil}
  end

  defp scope(assigns) do
    {target, beam, _task} = Scope.identity(assigns)
    if is_atom(beam) and not is_nil(beam) and Scope.available?(assigns), do: {target, beam}
  end

  defp put(socket, state), do: assign(socket, :task_filter, state)

  # Keep one worker per scope; only the current debounce may authorize the
  # follow-up read, whether the obsolete worker finishes before or after it.
  defp maybe_load(socket) do
    state = socket.assigns.task_filter

    if connected?(socket) and not is_nil(state.scope) and not state.request? and
         (state.refresh == :ready or (is_nil(state.refresh) and state.status == :idle)),
       do: spawn_load(socket, state),
       else: socket
  end

  defp spawn_load(socket, %{scope: {_target, beam}} = state) do
    state = %{state | seq: state.seq + 1, status: :loading, request?: true, refresh: nil}
    tag = {:agents_task_choices_loaded, state.scope, state.seq}

    case SafeCall.start(self(), tag, fn -> fetch(beam) end) do
      {:ok, _pid} -> put(socket, state)
      {:error, _reason} -> put(socket, %{state | status: :error, request?: false})
    end
  end

  defp apply_result(state, {:ok, {:ok, choices}}) when is_list(choices) do
    choices =
      Enum.filter(choices, fn
        %{label: label} = choice when is_binary(label) -> running_row?(choice)
        _ -> false
      end)

    %{state | choices: choices, status: :ready}
  end

  defp apply_result(state, _result), do: %{state | status: :error}

  defp fetch(beam) do
    runner = Seam.get(:agents_task_choices_runner, &default_fetch/2)

    case runner.(beam, status: :running) do
      {:ok, %{rows: rows}} when is_list(rows) -> {:ok, project_rows(rows)}
      %{rows: rows} when is_list(rows) -> {:ok, project_rows(rows)}
      {:ok, rows} when is_list(rows) -> {:ok, project_rows(rows)}
      rows when is_list(rows) -> {:ok, project_rows(rows)}
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_task_choices}
    end
  end

  defp default_fetch(beam, status: :running),
    do: NodeContext.call_remote(beam, RemoteAPI, :list_tasks_summary, [[:running]])

  defp project_rows(rows) do
    rows
    |> Enum.filter(&running_row?/1)
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(&Map.put(project(&1), :status, :running))
    |> Enum.sort_by(&{&1.label, &1.id})
  end

  defp running_row?(%{id: id, status: :running}) when is_binary(id),
    do: not is_nil(Scope.task_id(id))

  defp running_row?(_row), do: false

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
