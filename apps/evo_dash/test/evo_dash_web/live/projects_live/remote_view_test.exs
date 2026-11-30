defmodule EvoDashWeb.ProjectsLive.RemoteViewTest do
  # Component-level renders (no LiveView mount, no VCT mutations): the task
  # configuration panel is shared by local and remote projects, and its
  # virtual-node degrade is pure rendering.
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias EvoDashWeb.ProjectComponents
  alias EvoDashWeb.ProjectsLive.RemoteView
  alias EvoGit.Core.ForeignRepo

  @legacy "Legacy: foreign repos are additional codebases accessible to agents during task execution"
  @virtual_note "Project settings, foreign repositories and the branch/git card are not available for a virtual node: a vct:/// node owns no repository, it only hosts context (CONTEXT.md)."

  describe "task_configuration/1 for a virtual (`vct:///workspaces/<slug>`) node" do
    test "keeps Task Options and swaps the Project Settings body for ONE honest note" do
      html =
        render_component(&RemoteView.task_configuration/1,
          active_project_path: "vct:///workspaces/group",
          virtual_node?: true,
          foreign_repos: [
            %ForeignRepo{id: "original", root: "/home/user/original", writable: true}
          ],
          show_add_foreign_repo_form: true
        )

      doc = Floki.parse_document!(html)

      # Task Options are per-RUN choices, so they stay: archive, persist agent
      # state and the build-system selector are all valid for a virtual node.
      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#task-options #task-options-title")
      assert [_] = Floki.find(doc, "#task-options input[name=archive][form=task-form]")
      assert [_] = Floki.find(doc, "#task-options #persist-agent-state-toggle")

      # The disclosure itself stays, with its summary title.
      assert [_] = Floki.find(doc, "#workbench-task-settings")
      assert [_] = Floki.find(doc, "#workbench-task-settings #workbench-task-settings-title")

      # …but its BODY is the single virtual-node note instead of the
      # genesis.toml project-settings form.
      assert [note] = Floki.find(doc, "#workbench-task-settings #project-settings-virtual-node")
      assert Floki.attribute(note, "role") == ["status"]

      note_classes = note |> Floki.attribute("class") |> List.first() |> String.split()
      assert "text-sm" in note_classes
      assert "text-base-content/70" in note_classes
      assert "pb-4" in note_classes
      assert Floki.text(note) =~ @virtual_note
      assert Floki.text(note) =~ "vct:///"

      # No genesis.toml project-settings control renders …
      assert Floki.find(doc, "#task-advanced-options") == []
      refute Floki.text(doc) =~ "genesis.toml found"
      refute Floki.text(doc) =~ "Project Root"
      refute Floki.text(doc) =~ "Foreign Repositories"
      assert Floki.find(doc, "input[name=path]") == []

      # … and neither does any foreign-repository add/edit/save control, even
      # when the assigns would otherwise render the open add form.
      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "form[phx-submit=save_foreign_repo]") == []
      assert Floki.find(doc, "[phx-click=toggle_add_foreign_repo_form]") == []
      assert Floki.find(doc, "[phx-click=edit_foreign_repo]") == []
      assert Floki.find(doc, "#foreign-repo-path-input") == []
      refute Floki.text(doc) =~ @legacy

      # Nothing in this state can probe the `vct:` target: no path-autocomplete,
      # directory-picker or file-picker hook ever renders against a point that
      # owns no repository.
      assert Floki.find(doc, "[phx-hook]") == []
    end

    test "evolve mode keeps the advanced Task Options (Starting Node, commit) and no path picker" do
      html =
        render_component(&RemoteView.task_configuration/1,
          active_project_path: "vct:///workspaces/group",
          virtual_node?: true,
          task_mode: "evolve_simple",
          task_starting_commit: "release/next",
          show_add_foreign_repo_form: true
        )

      doc = Floki.parse_document!(html)

      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#task-options #task-advanced-options")
      assert [_] = Floki.find(doc, "#task-advanced-options #task-node-path[name=node_path]")
      assert [_] = Floki.find(doc, "#task-advanced-options input[name=starting_commit]")
      assert [_] = Floki.find(doc, "#project-settings-virtual-node[role=status]")

      # The only hook left is the disclosure's motion hook — never a hook that
      # reads the filesystem or RPCs the `vct:` point.
      assert Floki.find(doc, "[phx-hook=PathAutocomplete]") == []
      assert Floki.find(doc, "[phx-hook=DirectoryPicker]") == []
      assert Floki.find(doc, "[phx-hook=FilePicker]") == []

      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "#foreign-repo-path-input") == []
      refute Floki.text(doc) =~ @legacy
    end

    test "project_settings_tab/1 degrades the same way when called directly" do
      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: "vct:///workspaces/group",
          virtual_node?: true,
          show_add_foreign_repo: true
        )

      doc = Floki.parse_document!(html)
      assert [_] = Floki.find(doc, "#project-settings-virtual-node[role=status]")
      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "#foreign-repo-path-input") == []
      assert Floki.text(doc) =~ @virtual_note
    end
  end

  describe "task_configuration/1 default (repository-backed) node" do
    test "keeping the default renders Task Options and Project Settings unchanged" do
      html =
        render_component(&RemoteView.task_configuration/1,
          active_project_path: "/home/user/project",
          task_mode: "evolve_simple",
          show_add_foreign_repo_form: true
        )

      doc = Floki.parse_document!(html)
      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#workbench-task-settings")
      assert [_] = Floki.find(doc, "form[phx-submit=add_foreign_repo]")
      assert Floki.find(doc, "#project-settings-virtual-node") == []
      assert Floki.text(doc) =~ @legacy
    end
  end
end
