defmodule EvoDashWeb.ProjectsLive.RemoteViewTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias EvoDashWeb.ProjectsLive.RemoteView

  test "genesis task configuration renders run options, not a project editor" do
    doc =
      render_configuration(
        task_mode: "genesis_existing",
        task_archive: true,
        persist_agent_state?: false,
        build_systems: [%{id: "mix", name: "Mix"}],
        task_build_system: "mix"
      )

    assert [options] = Floki.find(doc, "#task-options[aria-labelledby=task-options-title]")
    assert [title] = Floki.find(options, "h2#task-options-title")
    assert Floki.text(title) =~ "Task Options"

    assert [_] = Floki.find(options, "input[name=archive][form=task-form][checked]")
    assert [_] = Floki.find(options, "#persist-agent-state-toggle:not([checked])")
    assert Floki.find(options, "#task-advanced-options") == []

    assert [selected] =
             Floki.find(options, "select[name=build_system][form=task-form] option[selected]")

    assert Floki.attribute(selected, "value") == ["mix"]
    assert Floki.text(selected) =~ "Mix"

    assert Floki.find(doc, "#workbench-task-settings, #workspace-settings-inline") == []
    assert Floki.find(doc, "#project-workspace-details, #project-workspace-members, dialog") == []
  end

  test "evolve task configuration preserves prefilled advanced options and omits Build System" do
    doc =
      render_configuration(
        task_mode: "evolve_simple",
        task_node_path: "./src",
        task_starting_commit: "release/next",
        task_resume_from: "previous-task"
      )

    assert [options] = Floki.find(doc, "#task-options")
    assert Floki.find(options, "select[name=build_system]") == []
    assert [_] = Floki.find(options, "input[name=archive][form=task-form]:not([checked])")
    assert [_] = Floki.find(options, "#persist-agent-state-toggle[checked]")
    assert [advanced] = Floki.find(options, "details#task-advanced-options[open]")

    for {name, value} <- [
          {"node_path", "./src"},
          {"starting_commit", "release/next"},
          {"resume_from", "previous-task"}
        ] do
      assert [input] = Floki.find(advanced, "input[name=#{name}][form=task-form]")
      assert Floki.attribute(input, "value") == [value]
    end
  end

  defp render_configuration(assigns) do
    render_component(&RemoteView.task_configuration/1, assigns) |> Floki.parse_document!()
  end
end
