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

  # A virtual node owns no repository to scaffold: a genesis request — a
  # crafted payload, a restored/legacy mode or a direct caller — settles on the
  # evolve default instead of failing at submit.
  test "a genesis request for a workspace target settles on evolve/simple" do
    assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), @workspace_point) ==
             {:evolve, "simple"}

    assert TaskSubmit.settle(TaskSubmit.mode("genesis_existing"), @workspace_point) ==
             {:evolve, "simple"}

    assert TaskSubmit.settle({:genesis, "new"}, @workspace_point) == {:evolve, "simple"}

    assert {:ok, opts} =
             TaskSubmit.build_opts(
               "Scaffold something",
               :genesis,
               "new",
               @workspace_point,
               %{},
               assigns()
             )

    assert opts[:mode] == "simple"
    assert opts[:objective] == "Scaffold something"
    refute Keyword.has_key?(opts, :prompt)
    refute Keyword.has_key?(opts, :build_system)
  end

  test "settle leaves every project target and every evolve pair unchanged" do
    assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), "/repo") == {:genesis, "new"}

    assert TaskSubmit.settle(TaskSubmit.mode("evolve_simple"), @workspace_point) ==
             {:evolve, "simple"}

    assert TaskSubmit.settle(TaskSubmit.mode("custom_agent"), @workspace_point) ==
             {:evolve, "custom"}

    assert TaskSubmit.settle_ui_mode("genesis_new", @workspace_point) == "evolve_simple"
    assert TaskSubmit.settle_ui_mode("genesis_existing", @workspace_point) == "evolve_simple"
    assert TaskSubmit.settle_ui_mode("evolve_simple", @workspace_point) == "evolve_simple"
    assert TaskSubmit.settle_ui_mode("custom_agent", @workspace_point) == "custom_agent"
    assert TaskSubmit.settle_ui_mode("genesis_new", "/repo") == "genesis_new"
  end
end
