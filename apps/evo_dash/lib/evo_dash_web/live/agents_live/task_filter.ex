defmodule EvoDashWeb.AgentsLive.TaskFilter do
  @moduledoc "Owns the node-scoped Recent Tasks chooser and bounded older-task search."

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_patch: 2]

  alias EvoDash.{NodeContext, SafeCall, Seam}
  alias EvoDashWeb.AgentsLive.Scope
  alias EvoDashWeb.Helpers
  alias EvoGit.AgentScheduler.RemoteAPI

  @limit 25
  @objective_bytes 96
  @query_bytes 256
  @recent {"", 0}

  @doc "Load once per available node context; task/agent URL changes reuse the same choices."
  def start(socket) do
    socket |> sync() |> maybe_load()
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
      %{dirty: true} ->
        state = %{state | dirty: false, reload: true}
        state = if state.page == @recent, do: state, else: %{state | recent: nil}
        socket |> put(state) |> maybe_load()

      _ ->
        socket
    end
  end

  @doc "Retry the current failed page without reloading the agent roster."
  def retry(socket) do
    change_filter(socket, fn
      %{status: :error} = state -> %{state | status: :idle}
      state -> state
    end)
  end

  @doc "Open search without requerying Recent Tasks, or close it and restore that page."
  def toggle_search(socket) do
    change_filter(socket, fn
      %{search_open?: true} = state -> %{change_page(state, @recent) | search_open?: false}
      state -> %{state | search_open?: true}
    end)
  end

  @doc "Search the current node; a changed query always starts at the first page."
  def search(socket, %{"query" => query}) when is_binary(query) do
    change_filter(socket, fn
      %{search_open?: true, page: {previous, _}} = state ->
        query = normalize_query(query)
        if query == previous, do: state, else: change_page(state, {query, 0})

      state ->
        state
    end)
  end

  def search(socket, _params), do: {:noreply, socket}

  @doc "Move one page in the given direction; the browser never supplies an offset."
  def page(socket, %{"direction" => direction}) do
    change_filter(socket, fn
      %{search_open?: true, page: {query, offset}} = state ->
        case direction do
          "previous" ->
            if previous?(state), do: change_page(state, {query, offset - @limit}), else: state

          "next" ->
            if more?(state), do: change_page(state, {query, offset + @limit}), else: state

          _ ->
            state
        end

      state ->
        state
    end)
  end

  def page(socket, _params), do: {:noreply, socket}

  def loaded(socket, scope, seq, result) do
    case socket.assigns[:task_filter] do
      %{scope: ^scope, seq: ^seq, request: page} = state
      when not is_nil(scope) and not is_nil(page) ->
        if scope == scope(socket.assigns) do
          state = apply_result(%{state | request: nil}, page, result)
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
      search_open?: state.search_open?,
      query: elem(state.page, 0),
      recent?: state.page == @recent,
      page_number: div(elem(state.page, 1), @limit) + 1,
      previous?: previous?(state),
      next?: more?(state),
      disabled?: is_nil(node_scope),
      status: if(is_nil(node_scope), do: :unavailable, else: state.status)
    }
  end

  defp new(scope, seq) do
    %{
      scope: scope,
      seq: seq,
      search_open?: false,
      page: @recent,
      choices: [],
      total: nil,
      recent: nil,
      request: nil,
      status: :idle,
      dirty: false,
      reload: false
    }
  end

  defp scope(assigns) do
    {target, beam, _task} = Scope.identity(assigns)
    if is_atom(beam) and not is_nil(beam) and Scope.available?(assigns), do: {target, beam}
  end

  defp put(socket, state), do: assign(socket, :task_filter, state)

  defp change_filter(socket, fun) do
    socket = sync(socket)
    state = socket.assigns.task_filter

    if connected?(socket) and not is_nil(state.scope),
      do: {:noreply, socket |> put(fun.(state)) |> maybe_load()},
      else: {:noreply, socket}
  end

  defp change_page(%{page: page} = state, page), do: state

  defp change_page(state, page) do
    state = %{state | page: page, choices: [], total: nil, status: :idle, reload: false}

    case {page, state.recent, state.request} do
      {@recent, {choices, total}, _} -> %{state | choices: choices, total: total, status: :ready}
      {^page, _, ^page} -> %{state | status: :loading}
      _ -> state
    end
  end

  defp previous?(%{page: {_, offset}, status: status}),
    do: offset > 0 and status in [:ready, :error]

  defp more?(%{status: :ready, page: {_, offset}, total: total}) when is_integer(total),
    do: offset + @limit < total

  defp more?(_state), do: false

  defp normalize_query(query) do
    %{text: prefix} = Helpers.blob_preview(query, @query_bytes)
    if String.valid?(prefix), do: String.trim(prefix), else: ""
  end

  # Keep one worker per scope. Page changes clear the offered options immediately;
  # the admitted receipt starts only the latest requested page.
  defp maybe_load(socket) do
    state = socket.assigns.task_filter

    if connected?(socket) and not is_nil(state.scope) and is_nil(state.request) and
         (state.status == :idle or state.reload),
       do: spawn_load(socket, state),
       else: socket
  end

  defp spawn_load(socket, %{scope: {_target, beam}, page: page} = state) do
    state = if state.dirty and page != @recent, do: %{state | recent: nil}, else: state

    state = %{
      state
      | seq: state.seq + 1,
        status: :loading,
        request: page,
        dirty: false,
        reload: false
    }

    tag = {:agents_task_choices_loaded, state.scope, state.seq}

    case SafeCall.start(self(), tag, fn -> fetch(beam, page) end) do
      {:ok, _pid} -> put(socket, state)
      {:error, _reason} -> put(socket, %{state | status: :error, request: nil})
    end
  end

  defp apply_result(state, page, {:ok, {:ok, {choices, total} = data}}) do
    state =
      if page == @recent and (state.page == @recent or not state.reload),
        do: %{state | recent: data},
        else: state

    if state.page == page do
      {query, offset} = page
      offset = if is_integer(total), do: min(offset, last_offset(total)), else: offset
      %{state | page: {query, offset}, choices: choices, total: total, status: :ready}
    else
      state
    end
  end

  defp apply_result(%{page: page} = state, page, _result), do: %{state | status: :error}
  defp apply_result(state, _page, _result), do: state

  defp last_offset(total), do: div(max(total - 1, 0), @limit) * @limit

  defp fetch(beam, {query, offset}) do
    runner = Seam.get(:agents_task_choices_runner, &default_fetch/2)
    opts = [limit: @limit, offset: offset]
    opts = if query == "", do: opts, else: opts ++ [search: query]

    case runner.(beam, opts) do
      {:ok, %{rows: rows} = page} when is_list(rows) -> project_page(rows, page)
      %{rows: rows} = page when is_list(rows) -> project_page(rows, page)
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_task_choices}
    end
  end

  defp project_page(rows, page) do
    total = page[:total]
    total = if is_integer(total) and total >= 0, do: total
    {:ok, {project_rows(rows), total}}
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
