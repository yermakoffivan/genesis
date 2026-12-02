defmodule EvoDashWeb.WorkbenchShell.Scope do
  @moduledoc """
  Signs the route inputs rendered by the page for the detached workbench.

  The browser-visible token carries route metadata and a binding to the
  owning page and transport, never sidebar data. During the disconnected
  render the task projection stays in the HTTP request process.
  """

  alias EvoDashWeb.Endpoint

  @salt "workbench shell scope"
  @transport_key {__MODULE__, :transport}
  @rendered_scope_key {__MODULE__, :rendered_scope}
  @route_keys [
    :current_page,
    :current_node_id,
    :current_session_id,
    :workbench_project,
    :workbench_context_name,
    :workbench_task,
    :workbench_history_scope_pending?,
    :workbench_new_conversation?,
    :workbench_git_project
  ]

  @doc "Captures the owning page's LiveView transport at mount (nil during SSR)."
  def begin(transport) when is_pid(transport) or is_nil(transport) do
    case Process.delete(@rendered_scope_key) do
      # The Plug.Conn-rendered shell inherits the route's on_mount hook.
      # Only a seed already handed off by the root layout survives that mount.
      {:handoff, scope, projection} when is_nil(transport) ->
        Process.put(@rendered_scope_key, {:shell_mount, scope, projection})

      _ ->
        :ok
    end

    Process.put(@transport_key, transport)
    :ok
  end

  @doc "Signs the connected page's scope or captures the disconnected page's task projection."
  def token(assigns) when is_map(assigns) do
    scope = route_scope(assigns)

    case Process.get(@transport_key, :unmounted) do
      nil ->
        projection = %{
          running_tasks: task_rows(assigns[:running_tasks]),
          pending_tasks: task_rows(assigns[:pending_tasks])
        }

        Process.put(@rendered_scope_key, {:disconnected, scope, projection})
        nil

      transport when is_pid(transport) ->
        connected_token(scope, transport)

      :unmounted ->
        nil
    end
  end

  @doc "Hands off the disconnected render to the shell and returns only its route metadata."
  def rendered do
    case Process.get(@rendered_scope_key) do
      {:disconnected, scope, projection} ->
        Process.put(@rendered_scope_key, {:handoff, scope, projection})
        scope

      _ ->
        %{}
    end
  end

  @doc "Consumes the disconnected task projection for the exact route, even on a mismatch."
  def take_rendered_tasks(scope) do
    if Process.get(@transport_key, :unmounted) == nil do
      Process.delete(@transport_key)

      case Process.delete(@rendered_scope_key) do
        {:shell_mount, ^scope, projection} -> projection
        _ -> %{}
      end
    else
      %{}
    end
  end

  @doc "Keeps only browser-safe route scalars; absent keys leave the chrome defaults intact."
  def route_scope(assigns) when is_map(assigns) do
    assigns
    |> Map.take(@route_keys)
    |> Map.filter(fn {_, value} -> is_binary(value) or is_atom(value) or is_integer(value) end)
  end

  def route_scope(_assigns), do: %{}

  @doc "Checks a subscription's scope against the current render in the owning page."
  def current?(scope), do: match?({^scope, _}, Process.get(@rendered_scope_key))

  @doc "Authenticates a token for this transport before addressing its owning page."
  def verify(token, transport) when is_binary(token) and is_pid(transport) do
    with {:ok, {pid, ^transport, revision, scope}}
         when is_pid(pid) and is_integer(revision) and is_map(scope) <-
           Phoenix.Token.verify(Endpoint, @salt, token),
         true <- node(pid) == node() and Process.alive?(pid) do
      {:ok, pid, revision, scope}
    else
      _ -> :error
    end
  end

  def verify(_token, _transport), do: :error

  defp connected_token(scope, transport) do
    case Process.get(@rendered_scope_key) do
      {^scope, token} ->
        token

      _ ->
        token = sign(scope, transport)
        Process.put(@rendered_scope_key, {scope, token})
        token
    end
  end

  # Keep only inputs used by the sidebar renderer, not arbitrary task options
  # or the rest of the registry summary.
  defp task_rows(rows) when is_list(rows) do
    for %{id: id, status: status} = row <- rows,
        is_integer(id) or not is_nil(text(id)),
        is_atom(status) do
      %{
        id: to_string(id),
        status: status,
        project_path: text(Map.get(row, :project_path)),
        session_mode: text(Map.get(row, :session_mode)),
        started_at: timestamp(Map.get(row, :started_at)),
        finished_at: timestamp(Map.get(row, :finished_at)),
        opts: task_labels(Map.get(row, :opts))
      }
    end
  end

  defp task_rows(_rows), do: []

  defp task_labels(opts) when is_map(opts),
    do: opts |> Map.take([:objective, :prompt]) |> Map.to_list() |> task_labels()

  defp task_labels(opts) when is_list(opts) do
    for {key, value} <- opts,
        key in [:objective, :prompt],
        label = text(value),
        do: {key, label}
  end

  defp task_labels(_opts), do: []

  defp text(value) when is_binary(value), do: if(String.valid?(value), do: value)
  defp text(_value), do: nil

  defp timestamp(%DateTime{} = value), do: value
  defp timestamp(_value), do: nil

  defp sign(scope, transport) do
    revision = System.unique_integer([:positive, :monotonic])

    Phoenix.Token.sign(Endpoint, @salt, {self(), transport, revision, scope},
      local: true,
      max_age: :infinity
    )
  end
end
