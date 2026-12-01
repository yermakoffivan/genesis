defmodule EvoDashWeb.ProjectsLive.StatePersistenceTest do
  @moduledoc """
  Pure unit tests for `EvoDashWeb.ProjectsLive.StatePersistence`'s draft scope.

  A PROJECT is a workspace (`docs/workspace-model.md`), so the draft scope token
  is the selected workspace's POINT (`vct:///workspaces/<slug>`): the active
  project's point, the URL/reconnect `"project"` param when it is already a
  point, or the workspace point covering the raw OS path. Only a path no loaded
  workspace covers stays the raw absolute OS path. The `foreign_repos` persist/
  restore pair is retired with the task opt itself (§4).
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.StatePersistence

  @workspace_point "vct:///workspaces/foobar"

  # The core's flat `t:EvoGit.VCT.workspace_entry/0` shape the page holds.
  defp workspace_entry(point, members) do
    %{
      slug: point |> String.replace_prefix("vct:///workspaces/", ""),
      name: "Foobar",
      description: nil,
      point: point,
      path: "/data/vct/workspaces/foobar",
      members: members,
      missing: [],
      nested: []
    }
  end

  defp member(id, path) do
    %{id: id, role: "primary", name: id, path: path, point: "vct:///projects/#{id}"}
  end

  describe "draft_scope/1 — workspace selection" do
    test "answers the selected workspace's point" do
      assigns = %{
        active_project: %{name: "Foobar", point: @workspace_point, path: nil},
        active_project_path: @workspace_point,
        projects: [workspace_entry(@workspace_point, [member("repo", "/Source/repo")])]
      }

      assert StatePersistence.draft_scope(assigns) == @workspace_point
    end

    test "answers the workspace point carried by the reconnect project param" do
      assigns = %{workbench_reconnect_params: %{"project" => @workspace_point}}

      assert StatePersistence.draft_scope(assigns) == @workspace_point
    end

    test "an OS path covered by a loaded member answers that workspace's point" do
      assigns = %{
        active_project: nil,
        active_project_path: "/Source/repo",
        projects: [workspace_entry(@workspace_point, [member("repo", "/Source/repo")])]
      }

      assert StatePersistence.draft_scope(assigns) == @workspace_point
    end

    test "an OS path no loaded workspace covers stays raw" do
      assigns = %{active_project: nil, active_project_path: "/Source/repo", projects: []}

      assert StatePersistence.draft_scope(assigns) == "/Source/repo"
    end

    test "the resulting token keeps the byte-identical dashboard_state key" do
      token = StatePersistence.draft_scope(%{active_project_path: @workspace_point})

      assert DraftScope.store_key("local", token) ==
               "dashboard_state:" <> Jason.encode!(["local", token])

      assert DraftScope.store_key("local", token) ==
               ~S(dashboard_state:["local","vct:///workspaces/foobar"])
    end
  end
end
