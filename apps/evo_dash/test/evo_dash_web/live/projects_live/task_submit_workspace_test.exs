defmodule EvoDashWeb.ProjectsLive.TaskSubmitWorkspaceTest do
  @moduledoc """
  A submitted workspace point is an executable read-only virtual node whose
  linked members ARE its extra roots, so `TaskSubmit.build_opts/6` must not
  forward `:foreign_repos` for it — while a project scope keeps forwarding them
  unchanged and the assigns are never mutated.
  """
  use ExUnit.Case, async: true
  alias EvoDashWeb.ProjectsLive.{Project, TaskSubmit}

  @workspace_point "vct:///workspaces/foobar"
  @foreign_repos [%{id: "extra", root: "/extra", writable: false}]

  # A usable local picker bundle so `LaunchOptions.apply/2` accepts the launch.
  defp assigns do
    %{
      foreign_repos: @foreign_repos,
      model_selection:
        Project.load_model_selection_from_config(
          %{
            llm: %{
              providers: [
                %{
                  id: "account-a",
                  provider: "anthropic",
                  models: ["plain-model"],
                  default_model: "plain-model"
                }
              ]
            }
          },
          false
        ),
      model_selection_scope: nil,
      model_selection_ready?: true,
      selected_model_spec: %{},
      staged_attachments: []
    }
  end

  test "a workspace point path forwards no foreign repos and keeps the point" do
    assigns = assigns()

    assert {:ok, opts} =
             TaskSubmit.build_opts(
               "Evolve the node",
               :evolve,
               "simple",
               @workspace_point,
               %{},
               assigns
             )

    assert opts[:path] == @workspace_point
    refute Keyword.has_key?(opts, :foreign_repos)
    assert assigns.foreign_repos == @foreign_repos
  end

  test "an OS project path still forwards the foreign repos unchanged" do
    assigns = assigns()

    assert {:ok, opts} =
             TaskSubmit.build_opts("Evolve the repo", :evolve, "simple", "/repo", %{}, assigns)

    assert opts[:path] == "/repo"
    assert opts[:foreign_repos] == @foreign_repos
    assert assigns.foreign_repos == @foreign_repos
  end
end
