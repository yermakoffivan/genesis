defmodule EvoDashWeb.ProjectsLive.PhysicalPathTest do
  @moduledoc """
  The pure half of the Projects page's physical-path read: the in-memory point
  lookup (never a computed point) and the seq/node/point stale-guard the async
  continuation applies.
  """
  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.PhysicalPath

  @point "vct:///projects/alpha"
  @workspace "vct:///workspaces/group"

  defp socket(assigns) do
    %Phoenix.LiveView.Socket{assigns: Map.merge(%{physical_path: nil, __changed__: %{}}, assigns)}
  end

  describe "active_point/1" do
    test "prefers the activated project's own link point" do
      assert PhysicalPath.active_point(%{
               active_project: %{path: "/repo", point: @point},
               active_project_path: "/repo"
             }) == @point
    end

    test "falls back to the loaded VCT registry for a URL-activated project" do
      # The first handle_params run activates the URL project BEFORE the project
      # list lands, so the page falls back to the registry's own point entry.
      assert PhysicalPath.active_point(%{
               active_project: %{path: "/repo", name: "repo"},
               active_project_path: "/repo",
               projects: [
                 %{path: "/other", point: "vct:///projects/other"},
                 %{path: "/repo", point: @point}
               ]
             }) == @point
    end

    test "a workspace selection carries its own point as the execution path" do
      assert PhysicalPath.active_point(%{
               active_project: %{path: @workspace, point: @workspace, virtual_node?: true},
               active_project_path: @workspace
             }) == @workspace
    end

    test "no selection, an unlinked project or an older remote node has no point" do
      assert PhysicalPath.active_point(%{}) == nil

      assert PhysicalPath.active_point(%{
               active_project: %{path: "/repo", name: "repo"},
               active_project_path: "/repo",
               projects: []
             }) == nil
    end
  end

  describe "handle_result/5 stale guard" do
    setup do
      point = @point
      node = node()

      assigns = %{
        current_node: node,
        current_node_id: nil,
        active_project: %{path: "/repo", point: point},
        active_project_path: "/repo",
        physical_path: nil,
        physical_path_for: {node, point},
        physical_path_seq: 3
      }

      %{assigns: assigns, node: node, point: point}
    end

    test "applies the current generation's success", %{assigns: assigns, node: node, point: point} do
      socket =
        socket(assigns)
        |> PhysicalPath.handle_result(3, node, point, {:ok, {:ok, "/data/vct/projects/alpha"}})

      assert socket.assigns.physical_path == "/data/vct/projects/alpha"
    end

    test "degrades to nothing on an error answer or an exited call", %{
      assigns: assigns,
      node: node,
      point: point
    } do
      for result <- [{:ok, {:error, :enoent}}, {:error, {:exit, :timeout}}, :unexpected] do
        socket =
          socket(Map.put(assigns, :physical_path, "/stale"))
          |> PhysicalPath.handle_result(3, node, point, result)

        assert socket.assigns.physical_path == nil
      end
    end

    test "drops a result from an older generation, another node or another point", %{
      assigns: assigns,
      node: node,
      point: point
    } do
      for {seq, result_node, result_point} <- [
            {2, node, point},
            {3, :other@node, point},
            {3, node, "vct:///projects/other"}
          ] do
        socket =
          socket(Map.put(assigns, :physical_path, "/stale"))
          |> PhysicalPath.handle_result(seq, result_node, result_point, {:ok, {:ok, "/wrong"}})

        assert socket.assigns.physical_path == "/stale"
      end
    end
  end
end
