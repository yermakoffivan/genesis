defmodule EvoDashWeb.WorkbenchTopBar do
  @moduledoc """
  Shared selection policy for the workbench. The layout renders the History
  and Git controls; recent workspaces live in the sidebar, not in the header.
  """

  @doc """
  Resolves an explicit selection before a remembered one. The remembered
  selection is usable only for the current node id.
  """
  @spec resolve_selection(term(), term(), term(), term()) :: String.t() | nil
  def resolve_selection(active_project_path, project, cached, node_id) do
    selection(active_project_path) || selection(project) || cached_selection(cached, node_id)
  end

  defp cached_selection({node_id, value}, node_id), do: selection(value)
  defp cached_selection(_cached, _node_id), do: nil

  defp selection(value) when is_binary(value) and value != "", do: value
  defp selection(_value), do: nil
end
