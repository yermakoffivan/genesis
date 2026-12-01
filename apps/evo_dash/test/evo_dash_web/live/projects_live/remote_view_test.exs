defmodule EvoDashWeb.ProjectsLive.RemoteViewTest do
  # Component-level renders (no LiveView mount, no VCT mutations): a PROJECT is
  # a WORKSPACE (`docs/workspace-model.md` §1), so the shared task-configuration
  # panel no longer splits by target kind — Task Options always render and the
  # Project Settings disclosure body is the workspace editor (project name +
  # description, the ordered member repositories, unresolved refs and the
  # primary member's legacy genesis.toml facts). No foreign-repository
  # machinery exists any more.
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias EvoDashWeb.ProjectComponents
  alias EvoDashWeb.ProjectsLive.RemoteView

  @point "vct:///workspaces/group"
  @physical_path "/home/user/.genesis/vct/workspaces/group"
  @primary_path "/home/user/original"
  @member_path "/home/user/helper"

  describe "task_configuration/1 for a workspace (`vct:///workspaces/<slug>`) project" do
    test "renders Task Options, the Project Settings disclosure and the workspace editor" do
      doc = render_configuration()

      # Task Options are per-RUN choices, so they always render: archive,
      # persist agent state and the build-system selector.
      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#task-options #task-options-title")
      assert [_] = Floki.find(doc, "#task-options input[name=archive][form=task-form]")
      assert [_] = Floki.find(doc, "#task-options #persist-agent-state-toggle")

      # The disclosure itself stays, with its summary title …
      assert [_] = Floki.find(doc, "#workbench-task-settings")
      assert [_] = Floki.find(doc, "#workbench-task-settings #workbench-task-settings-title")
      assert Floki.text(Floki.find(doc, "#workbench-task-settings-title")) =~ "Project Settings"

      # … and its body is the workspace editor.
      assert [_] = Floki.find(doc, "#workbench-task-settings #project-workspace-details")

      # Editable display name and description, seeded from the drafts.
      assert [name_input] = Floki.find(doc, "#project-workspace-details #workspace-name-input")
      assert Floki.attribute(name_input, "value") == ["Group (edited)"]
      assert Floki.attribute(name_input, "disabled") == []

      assert [description] =
               Floki.find(doc, "#project-workspace-details #workspace-description-input")

      assert Floki.text(description) =~ "Edited description"

      # The permanent VCT point row carries the point and says it cannot change.
      assert [point_row] = Floki.find(doc, "#project-workspace-details [data-workspace-point]")
      assert Floki.attribute(point_row, "data-workspace-point") == [@point]
      assert Floki.text(point_row) =~ @point
      assert Floki.text(point_row) =~ "is permanent"
      assert Floki.text(point_row) =~ "only the display name and description can change"

      # Ordered member repository roster (first = primary).
      assert [_] = Floki.find(doc, "#project-workspace-members")

      member_rows = Floki.find(doc, "#project-workspace-members [data-workspace-member-id]")
      assert length(member_rows) == 2

      assert Enum.map(member_rows, &Floki.attribute(&1, "data-workspace-member-id")) == [
               ["original"],
               ["helper"]
             ]

      [primary_row, member_row] = member_rows
      assert Floki.text(primary_row) =~ @primary_path
      assert Floki.text(member_row) =~ @member_path

      assert [primary_badge] = Floki.find(primary_row, ".badge")
      assert String.trim(Floki.text(primary_badge)) == "Primary"
      assert Floki.attribute(primary_badge, "class") |> List.first() =~ "badge-primary"

      assert [member_badge] = Floki.find(member_row, ".badge")
      assert String.trim(Floki.text(member_badge)) == "Member"
      assert Floki.attribute(member_badge, "class") |> List.first() =~ "badge-ghost"

      # Reorder controls: snake_case payloads, first "up" and last "down" disabled.
      assert [primary_up, primary_down] =
               Floki.find(primary_row, "[phx-click=move_workspace_member]")

      assert Floki.attribute(primary_up, "phx-value-member-id") == ["original"]
      assert Floki.attribute(primary_up, "phx-value-direction") == ["up"]
      assert Floki.attribute(primary_up, "disabled") != []

      assert Floki.attribute(primary_down, "phx-value-member-id") == ["original"]
      assert Floki.attribute(primary_down, "phx-value-direction") == ["down"]
      assert Floki.attribute(primary_down, "disabled") == []

      assert [member_up, member_down] =
               Floki.find(member_row, "[phx-click=move_workspace_member]")

      assert Floki.attribute(member_up, "phx-value-member-id") == ["helper"]
      assert Floki.attribute(member_up, "phx-value-direction") == ["up"]
      assert Floki.attribute(member_up, "disabled") == []

      assert Floki.attribute(member_down, "phx-value-member-id") == ["helper"]
      assert Floki.attribute(member_down, "phx-value-direction") == ["down"]
      assert Floki.attribute(member_down, "disabled") != []

      # Remove is offered per member while more than one remains.
      assert [remove] = Floki.find(member_row, "[phx-click=remove_workspace_member]")
      assert Floki.attribute(remove, "phx-value-member-id") == ["helper"]
      assert Floki.attribute(remove, "disabled") == []

      # The add-repository form.
      assert [add_form] = Floki.find(doc, "#workspace-member-add")
      assert Floki.attribute(add_form, "phx-submit") == ["add_workspace_member"]
      assert [member_input] = Floki.find(add_form, "#workspace-member-input")
      assert Floki.attribute(member_input, "value") == ["/home/user/extra"]

      # Legacy genesis.toml facts, scoped to the PRIMARY member.
      assert Floki.text(doc) =~ "genesis.toml found"
      assert block_text(doc, "Project Root") =~ @primary_path

      # Dev-command rows, in their stable (sorted) order.
      assert Enum.map(
               Floki.find(doc, "[phx-click=run_command]"),
               &Floki.attribute(&1, "phx-value-command")
             ) ==
               [["format"], ["test"]]

      assert Floki.text(doc) =~ "mix format"
      assert Floki.text(doc) =~ "mix test"
    end

    test "renders no foreign-repository machinery anywhere" do
      doc = render_configuration()

      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "form[phx-submit=save_foreign_repo]") == []
      assert Floki.find(doc, "#foreign-repo-path-input") == []
      assert Floki.find(doc, "[phx-click=edit_foreign_repo]") == []
      assert Floki.find(doc, "[phx-click=toggle_add_foreign_repo_form]") == []
      assert Floki.find(doc, "input[name=base_sha]") == []

      # The retired virtual-node degrade is gone: a workspace project is a
      # first-class project surface with a real repository roster.
      assert Floki.find(doc, "#project-settings-virtual-node") == []

      refute Floki.text(doc) =~ "Foreign Repositories"
      refute Floki.text(doc) =~ "Writable"
    end

    test "reports unresolved member refs (missing and nested) with an unavailable badge" do
      workspace =
        workspace_entry(%{
          missing: [%{"point" => "vct:///projects/gone"}],
          nested: [%{"point" => "vct:///workspaces/other"}]
        })

      doc = render_configuration(workspace: workspace)

      missing_rows = Floki.find(doc, "#project-workspace-members [data-workspace-missing]")

      assert Enum.map(missing_rows, &Floki.attribute(&1, "data-workspace-missing")) == [
               ["vct:///projects/gone"],
               ["vct:///workspaces/other"]
             ]

      Enum.each(missing_rows, fn row ->
        assert Floki.text(row) =~ "vct:///"
        assert Floki.text(row) =~ "Repository unavailable"
      end)

      # The resolved members still render alongside the unresolved refs.
      assert length(Floki.find(doc, "#project-workspace-members [data-workspace-member-id]")) == 2
    end

    test "a workspace with no members renders the empty state and the add form" do
      doc = render_configuration(workspace: workspace_entry(%{members: []}))

      assert [_] = Floki.find(doc, "#workspace-no-members")
      assert [_] = Floki.find(doc, "#workspace-member-add")
      assert [_] = Floki.find(doc, "#workspace-member-add #workspace-member-input")

      assert Floki.find(doc, "#project-workspace-members [data-workspace-member-id]") == []
      assert Floki.find(doc, "[phx-click=move_workspace_member]") == []
      assert Floki.find(doc, "[phx-click=remove_workspace_member]") == []
    end

    test "a single member disables every reorder and remove control" do
      [only | _rest] = workspace_entry().members

      doc = render_configuration(workspace: workspace_entry(%{members: [only]}))

      assert [row] = Floki.find(doc, "#project-workspace-members [data-workspace-member-id]")

      assert [up, down] = Floki.find(row, "[phx-click=move_workspace_member]")
      assert Floki.attribute(up, "disabled") != []
      assert Floki.attribute(down, "disabled") != []

      assert [remove] = Floki.find(row, "[phx-click=remove_workspace_member]")
      assert Floki.attribute(remove, "disabled") != []

      # The add form stays available so the project can grow.
      assert [_] = Floki.find(doc, "#workspace-member-add")
    end

    test "renders the disabled loading state instead of crashing before the roster lands" do
      doc = render_configuration(workspace: nil)

      # Task Options and the disclosure still render.
      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#workbench-task-settings #project-workspace-details")

      assert [status] = Floki.find(doc, "#project-workspace-details [role=status]")
      assert Floki.text(status) =~ "Loading project"

      assert [name_input] = Floki.find(doc, "#project-workspace-details #workspace-name-input")
      assert Floki.attribute(name_input, "disabled") != []

      # Nothing member-editing renders while the entry is unknown.
      assert Floki.find(doc, "#workspace-member-add") == []
      assert Floki.find(doc, "#workspace-no-members") == []
    end

    test "evolve mode keeps the advanced Task Options and the primary-member config line" do
      doc =
        render_configuration(
          task_mode: "evolve_simple",
          task_starting_commit: "release/next",
          task_node_path: "./src",
          project_config: nil
        )

      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#task-options #task-advanced-options")

      assert [node_path] =
               Floki.find(doc, "#task-advanced-options #task-node-path[name=node_path]")

      assert Floki.attribute(node_path, "value") == ["./src"]

      assert [commit] = Floki.find(doc, "#task-advanced-options input[name=starting_commit]")
      assert Floki.attribute(commit, "value") == ["release/next"]

      # The workspace editor is still the disclosure body …
      assert [_] = Floki.find(doc, "#project-workspace-details")
      assert [_] = Floki.find(doc, "#project-workspace-members")

      # … and the genesis.toml line reflects the primary member's absent config.
      assert Floki.text(doc) =~ "No genesis.toml"
      refute Floki.text(doc) =~ "genesis.toml found"
    end
  end

  describe "ProjectComponents.project_settings_tab/1 (direct render)" do
    test "renders the same workspace editor as the shared panel's disclosure body" do
      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: @point,
          workspace: workspace_entry(),
          project_root: @primary_path,
          point: @point,
          physical_path: @physical_path
        )

      doc = Floki.parse_document!(html)

      assert [_] = Floki.find(doc, "#project-workspace-details")
      assert [_] = Floki.find(doc, "#project-workspace-members")

      # Without a draft the editor is seeded from the loaded entry itself.
      assert [name_input] = Floki.find(doc, "#workspace-name-input")
      assert Floki.attribute(name_input, "value") == ["Group"]

      assert [description] = Floki.find(doc, "#workspace-description-input")
      assert Floki.text(description) =~ "Two repositories behind one project"

      assert [point_row] = Floki.find(doc, "[data-workspace-point]")
      assert Floki.attribute(point_row, "data-workspace-point") == [@point]

      assert length(Floki.find(doc, "[data-workspace-member-id]")) == 2
      assert [_] = Floki.find(doc, "#workspace-member-add")

      # The read-only link identity row is part of the tab too.
      assert [identity] = Floki.find(doc, "#project-link-identity")
      assert Floki.text(identity) =~ @point

      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "#project-settings-virtual-node") == []
    end

    test "degrades to the same loading state when the workspace entry is unknown" do
      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: @point,
          workspace: nil
        )

      doc = Floki.parse_document!(html)

      assert [status] = Floki.find(doc, "#project-workspace-details [role=status]")
      assert Floki.text(status) =~ "Loading project"

      assert [name_input] = Floki.find(doc, "#workspace-name-input")
      assert Floki.attribute(name_input, "disabled") != []

      assert Floki.find(doc, "#workspace-member-add") == []
      assert Floki.find(doc, "[data-workspace-member-id]") == []
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # A workspace entry as the core's `EvoGit.VCT.workspace_entries/1` returns it:
  # one immutable slug, an editable name/description and an ORDERED member list.
  defp workspace_entry(overrides \\ %{}) do
    Map.merge(
      %{
        slug: "group",
        name: "Group",
        description: "Two repositories behind one project",
        point: @point,
        path: @physical_path,
        members: [
          %{
            id: "original",
            role: "primary",
            name: "original",
            path: @primary_path,
            point: "vct:///projects/original"
          },
          %{
            id: "helper",
            role: "member",
            name: "helper",
            path: @member_path,
            point: "vct:///projects/helper"
          }
        ],
        missing: [],
        nested: []
      },
      overrides
    )
  end

  # Renders the shared panel with a fully loaded workspace selection; a test
  # overrides only the assign it is about.
  defp render_configuration(overrides \\ []) do
    assigns =
      Keyword.merge(
        [
          active_project_path: @point,
          point: @point,
          physical_path: @physical_path,
          workspace: workspace_entry(),
          workspace_name_input: "Group (edited)",
          workspace_description_input: "Edited description",
          workspace_member_input: "/home/user/extra",
          project_root: @primary_path,
          project_config: %{"build_system" => "mix"},
          commands: %{"format" => "mix format", "test" => "mix test"}
        ],
        overrides
      )

    html = render_component(&RemoteView.task_configuration/1, assigns)
    Floki.parse_document!(html)
  end

  # The text of the innermost block that STARTS with `label` (the legacy
  # `label <p>` + `value <p>` pair), so a value can be pinned to its own row.
  defp block_text(doc, label) do
    doc
    |> Floki.find("div")
    |> Enum.map(fn div -> div |> Floki.text() |> String.trim() end)
    |> Enum.filter(&String.starts_with?(&1, label))
    |> Enum.min_by(&String.length/1, fn -> "" end)
  end
end
