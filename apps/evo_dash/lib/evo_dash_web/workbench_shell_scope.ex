defmodule EvoDashWeb.WorkbenchShell.Scope do
  @moduledoc """
  Signs the route inputs rendered by the page for the detached workbench.

  The browser-visible token carries route metadata and a binding to the
  owning page and transport, never sidebar data. The disconnected render
  records only route metadata for the shell's initial render.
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
    Process.delete(@rendered_scope_key)
    Process.put(@transport_key, transport)
    :ok
  end

  @doc "Records the route scope and signs it in the connected page's render process."
  def token(assigns) when is_map(assigns) do
    scope = route_scope(assigns)

    case Process.get(@rendered_scope_key) do
      {^scope, token} ->
        token

      _ ->
        token = sign(scope, Process.get(@transport_key))
        Process.put(@rendered_scope_key, {scope, token})
        token
    end
  end

  @doc "Returns the route metadata from the disconnected page render for the root layout."
  def rendered do
    case Process.get(@rendered_scope_key) do
      {scope, nil} -> scope
      _ -> %{}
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

  defp sign(_scope, nil), do: nil

  defp sign(scope, transport) do
    revision = System.unique_integer([:positive, :monotonic])

    Phoenix.Token.sign(Endpoint, @salt, {self(), transport, revision, scope},
      local: true,
      max_age: :infinity
    )
  end
end
