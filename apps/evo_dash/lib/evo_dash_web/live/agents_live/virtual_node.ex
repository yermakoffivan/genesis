defmodule EvoDashWeb.AgentsLive.VirtualNode do
  @moduledoc """
  The Agents page's ONE virtual-node scope decision.

  A VCT virtual-node task (`vct:///workspaces/<slug>`) owns no git repository, so
  its temporal (commit-history) view is meaningless: the page forces the spatial
  agent tree and never fetches a commit graph. Pure and total — an unscoped page
  (`virtual_node_task: false` in scope) is byte-identically ordinary.
  """

  alias EvoDashWeb.VirtualNodeFacts

  @type facts :: %{
          virtual_node?: boolean(),
          vct_point: String.t() | nil,
          vct_root_commit: String.t() | nil
        }

  @doc """
  The virtual-node facts of a scoped task: the canonical point (opts first, else
  the result's VCT point) and the VCT root commit carried by its result.
  A nil/non-virtual task answers an all-nil, `virtual_node?: false` facts map.
  """
  @spec facts(term()) :: facts()
  def facts(task) do
    if VirtualNodeFacts.virtual_node?(task) do
      result = result_of(task)

      %{
        virtual_node?: true,
        vct_point: VirtualNodeFacts.vct_point(task) || VirtualNodeFacts.vct_root_point(result),
        vct_root_commit: VirtualNodeFacts.vct_root_commit(result)
      }
    else
      %{virtual_node?: false, vct_point: nil, vct_root_commit: nil}
    end
  end

  @doc "The temporal view is unavailable for a virtual-node scoped task; an unscoped page stays unchanged."
  @spec commit_view_available?(map()) :: boolean()
  def commit_view_available?(assigns), do: assigns[:virtual_node_task] != true

  @doc "The effective left view: a virtual-node task always shows the spatial agent tree."
  @spec left_view(atom(), boolean()) :: atom()
  def left_view(_view, true), do: :tree
  def left_view(view, _virtual?), do: view

  defp result_of(%{result: result}), do: result
  defp result_of(%{"result" => result}), do: result
  defp result_of(_task), do: nil
end
