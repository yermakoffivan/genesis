defmodule EvoDashWeb.ProjectsLive.TaskSubmitWorkspaceTest do
  @moduledoc """
  A submitted workspace point is the top-level unit (`docs/workspace-model.md`):
  the workspace's member repositories ARE the task's repositories, so the
  retired `:foreign_repos` task opt is never emitted by `TaskSubmit.build_opts/6`
  — neither for a workspace point nor for an OS path — while a workspace whose
  loaded entry resolves to no member repository is refused up front with
  `{:error, :no_resolved_members}` and the assigns are never mutated.

  LAUNCH BOUNDARY (where this stops, and why): `do_task_submit/4`
  (`lib/evo_dash_web/live/projects_live/events/task.ex`) passes this module's
  opts VERBATIM to `TaskRegistry.start_task/2` inside an `EvoDash.SafeCall`
  child, so proving that a PAGE-LEVEL LAUNCHED task's STORED opts lack
  `:foreign_repos` needs a real launch: the run-wide `EvoGit.Store`/
  `EvoGit.TaskRegistry`, a real git repository fixture, a configured provider
  bundle and the sync module's launch awaits. That machinery belongs to the
  sibling suite — `../projects_live_test.exs`, `ProjectsLiveSyncTest`, describe
  "task_submit clears the prompt" (it pins the persisted `EvoGit.TaskInfo`'s
  `:mode`, `:objective`, `:node_path` and `:vct_point`) — and is deliberately
  NOT duplicated here: this directory pins the opts PRODUCER.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.TaskSubmit
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoDashWeb.ProjectsLive.Workspace

  @workspace_point "vct:///workspaces/foobar"
  @os_path "/repo"

  # A usable local picker bundle so `LaunchOptions.apply/2` accepts the launch.
  defp assigns(overrides) do
    Map.merge(
      %{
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
        staged_attachments: [],
        projects: [],
        active_project_path: nil
      },
      overrides
    )
  end

  # The loaded workspace entry for `@workspace_point`, in the core's flat
  # `t:EvoGit.VCT.workspace_entry/0` shape the page holds.
  defp workspace_entry(members, overrides \\ %{}) do
    Map.merge(
      %{
        slug: "foobar",
        name: "Foobar",
        description: nil,
        point: @workspace_point,
        path: "/data/vct/workspaces/foobar",
        members: members,
        missing: [],
        nested: []
      },
      overrides
    )
  end

  defp member(id, path, role \\ "member") do
    %{id: id, role: role, name: id, path: path, point: "vct:///projects/#{id}"}
  end

  defp resolved_member, do: member("repo", "/Source/repo", "primary")

  # The page assigns of a SELECTED workspace: the roster holds its entry and
  # `active_project_path` is the workspace point.
  defp workspace_assigns(members) do
    assigns(%{
      projects: [workspace_entry(members)],
      active_project_path: @workspace_point
    })
  end

  test "a workspace point keeps the point and emits no foreign_repos opt" do
    assigns = workspace_assigns([resolved_member()])
    before = assigns

    assert {:ok, opts} =
             TaskSubmit.build_opts(
               "Evolve the project",
               :evolve,
               "simple",
               @workspace_point,
               %{},
               assigns
             )

    assert opts[:path] == @workspace_point
    assert opts[:mode] == "simple"
    # `:foreign_repos` is RETIRED (`docs/workspace-model.md` §4): the workspace's
    # members are the task's repositories, so no such opt exists at all.
    refute Keyword.has_key?(opts, :foreign_repos)
    assert assigns == before
  end

  test "an OS project path emits no foreign_repos opt either" do
    assigns = assigns(%{active_project_path: @os_path})
    before = assigns

    assert {:ok, opts} =
             TaskSubmit.build_opts("Evolve the repo", :evolve, "simple", @os_path, %{}, assigns)

    assert opts[:path] == @os_path
    refute Keyword.has_key?(opts, :foreign_repos)
    assert assigns == before
  end

  # The 2-arity settlement has NO workspace entry to consult, so it stays
  # conservative: a genesis request on a workspace point settles on the evolve
  # default. The page passes the selected entry through `settle/3` /
  # `settle_ui_mode/3` to enable genesis (tests below).
  test "the 2-arity settlement keeps a genesis request for a workspace on evolve" do
    assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), @workspace_point) ==
             {:evolve, "simple"}

    assert TaskSubmit.settle(TaskSubmit.mode("genesis_existing"), @workspace_point) ==
             {:evolve, "simple"}

    assert TaskSubmit.settle({:genesis, "new"}, @workspace_point) == {:evolve, "simple"}

    assert TaskSubmit.settle_ui_mode("genesis_new", @workspace_point) == "evolve_simple"
    assert TaskSubmit.settle_ui_mode("genesis_existing", @workspace_point) == "evolve_simple"
  end

  test "genesis survives settlement for a workspace with a resolvable primary member" do
    entry = workspace_entry([resolved_member()])

    assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), @workspace_point, entry) ==
             {:genesis, "new"}

    assert TaskSubmit.settle(TaskSubmit.mode("genesis_existing"), @workspace_point, entry) ==
             {:genesis, "existing"}

    assert TaskSubmit.settle_ui_mode("genesis_new", @workspace_point, entry) == "genesis_new"

    assert TaskSubmit.settle_ui_mode("genesis_existing", @workspace_point, entry) ==
             "genesis_existing"
  end

  test "genesis falls back to evolve for a workspace with no resolvable primary member" do
    for entry <- [
          workspace_entry([]),
          workspace_entry([member("gone", nil, "primary")]),
          workspace_entry([member("blank", "", "primary")])
        ] do
      assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), @workspace_point, entry) ==
               {:evolve, "simple"}

      assert TaskSubmit.settle_ui_mode("genesis_new", @workspace_point, entry) ==
               "evolve_simple"
    end

    # A not-yet-loaded workspace (nil entry) is likewise settled conservatively.
    assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), @workspace_point, nil) ==
             {:evolve, "simple"}
  end

  test "build_opts/6 keeps a genesis request on a workspace whose primary member resolves" do
    assigns = workspace_assigns([resolved_member()])
    before = assigns

    assert {:ok, opts} =
             TaskSubmit.build_opts(
               "Scaffold the project",
               :genesis,
               "new",
               @workspace_point,
               %{},
               assigns
             )

    assert opts[:path] == @workspace_point
    assert opts[:mode] == "new"
    assert opts[:prompt] == "Scaffold the project"
    refute Keyword.has_key?(opts, :objective)
    refute Keyword.has_key?(opts, :foreign_repos)
    assert assigns == before
  end

  test "build_opts/6 settles genesis on a not-yet-loaded workspace to evolve" do
    assigns = assigns(%{projects: [], active_project_path: @workspace_point})

    assert {:ok, opts} =
             TaskSubmit.build_opts("Scaffold it", :genesis, "new", @workspace_point, %{}, assigns)

    assert opts[:mode] == "simple"
    assert opts[:objective] == "Scaffold it"
    refute Keyword.has_key?(opts, :prompt)
  end

  test ":genesis + custom is never rewritten, so the core's raise stays reachable" do
    entry = workspace_entry([resolved_member()])

    assert TaskSubmit.settle({:genesis, "custom"}, @workspace_point, entry) ==
             {:genesis, "custom"}

    assert TaskSubmit.settle({:genesis, "custom"}, @workspace_point) == {:genesis, "custom"}

    assert_raise ArgumentError, ~r/custom mode is evolve-only/, fn ->
      {type, mode} = TaskSubmit.settle({:genesis, "custom"}, @workspace_point, entry)
      EvoGit.TaskRegistry.RuntimeOpts.mode_atom(type, mode)
    end
  end

  test "settle leaves every project target and every evolve pair unchanged" do
    assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), @os_path) == {:genesis, "new"}

    assert TaskSubmit.settle(TaskSubmit.mode("evolve_simple"), @workspace_point) ==
             {:evolve, "simple"}

    assert TaskSubmit.settle(TaskSubmit.mode("custom_agent"), @workspace_point) ==
             {:evolve, "custom"}

    assert TaskSubmit.settle_ui_mode("genesis_new", @workspace_point) == "evolve_simple"
    assert TaskSubmit.settle_ui_mode("genesis_existing", @workspace_point) == "evolve_simple"
    assert TaskSubmit.settle_ui_mode("evolve_simple", @workspace_point) == "evolve_simple"
    assert TaskSubmit.settle_ui_mode("custom_agent", @workspace_point) == "custom_agent"
    assert TaskSubmit.settle_ui_mode("genesis_new", @os_path) == "genesis_new"
  end

  test "a loaded workspace with no resolved member refuses the launch" do
    for members <- [
          [],
          [member("gone", nil, "primary")],
          [member("blank", "", "primary")],
          [%{member("gone", nil, "primary") | point: nil}]
        ] do
      assigns = workspace_assigns(members)

      assert TaskSubmit.build_opts("Evolve it", :evolve, "simple", @workspace_point, %{}, assigns) ==
               {:error, :no_resolved_members},
             "expected #{inspect(members)} to refuse the launch"

      # The page's own gating agrees with the refusal.
      assert Workspace.launch_blocked?(Workspace.selected(assigns))
    end
  end

  test "the same workspace with ONE resolved member launches normally" do
    assigns = workspace_assigns([member("gone", nil, "primary"), resolved_member()])

    refute Workspace.launch_blocked?(Workspace.selected(assigns))

    assert {:ok, opts} =
             TaskSubmit.build_opts("Evolve it", :evolve, "simple", @workspace_point, %{}, assigns)

    assert opts[:path] == @workspace_point
    assert opts[:objective] == "Evolve it"
  end

  test "a not-yet-loaded workspace is left to the core's own refusal" do
    # No roster entry at all: the page cannot judge the workspace yet.
    for projects <- [[], [workspace_entry([], %{point: "vct:///workspaces/another"})]] do
      assigns = assigns(%{projects: projects, active_project_path: @workspace_point})

      refute Workspace.launch_blocked?(Workspace.selected(assigns))

      assert {:ok, opts} =
               TaskSubmit.build_opts(
                 "Evolve it",
                 :evolve,
                 "simple",
                 @workspace_point,
                 %{},
                 assigns
               )

      assert opts[:path] == @workspace_point
    end
  end

  test "launch_error_message/1 states the Workspace Settings fix and launch_blocked?/1 agrees" do
    assert Workspace.launch_error_message(:no_resolved_members) ==
             "This workspace has no repository yet. " <>
               "Add one in Workspace Settings before starting a task."

    # ONLY a workspace entry map with a `:members` key and zero resolved members
    # blocks a launch — nil, a plain map and a workspace with a member do not.
    refute Workspace.launch_blocked?(nil)
    refute Workspace.launch_blocked?(%{})
    refute Workspace.launch_blocked?(%{name: "x", path: "/repo"})
    refute Workspace.launch_blocked?(workspace_entry([resolved_member()]))

    assert Workspace.launch_blocked?(workspace_entry([]))
    assert Workspace.launch_blocked?(workspace_entry([member("gone", nil, "primary")]))
    assert Workspace.launch_blocked?(workspace_entry([member("blank", "")]))
  end
end
