defmodule EvoDashWeb.WorkbenchShell.Scope do
  @moduledoc """
  Signs the route inputs rendered by the page for the detached workbench.

  The token is visible to the browser, so it carries only chrome metadata.
  It is reusable while the rendered scope is unchanged, not across a route
  change (including leaving and returning to the same scope).
  """

  alias EvoDashWeb.Endpoint

  @salt "workbench shell scope"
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

  @doc "Signs the route scope in the owning page's render process."
  def token(assigns) when is_map(assigns) do
    scope =
      assigns
      |> Map.take(@route_keys)
      |> Map.filter(fn {_, value} -> is_binary(value) or is_atom(value) or is_integer(value) end)

    case Process.get(@rendered_scope_key) do
      {^scope, token} ->
        token

      _ ->
        revision = System.unique_integer([:positive, :monotonic])

        token =
          Phoenix.Token.sign(Endpoint, @salt, {self(), revision, scope},
            local: true,
            max_age: :infinity
          )

        Process.put(@rendered_scope_key, {scope, token})
        token
    end
  end

  @doc "Checks a subscription's scope against the current render in the owning page."
  def current?(scope), do: match?({^scope, _}, Process.get(@rendered_scope_key))

  @doc "Authenticates a scope before addressing the page process."
  def verify(token) when is_binary(token) do
    with {:ok, {pid, revision, scope}} when is_pid(pid) and is_integer(revision) and is_map(scope) <-
           Phoenix.Token.verify(Endpoint, @salt, token),
         true <- node(pid) == node() and Process.alive?(pid) do
      {:ok, pid, revision, scope}
    else
      _ -> :error
    end
  end

  def verify(_token), do: :error
end
