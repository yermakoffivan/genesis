defmodule EvoDashWeb.ProjectsLive.RemoteViewTest do
  # Component-level renders (no LiveView mount, no VCT mutations): the task
  # configuration panel is shared by local and remote projects, so its
  # virtual-node degrade is pure rendering.
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias EvoDashWeb.ProjectComponents
  alias EvoDashWeb.ProjectsLive.RemoteView
  alias EvoGit.Core.ForeignRepo

  @legacy "Legacy: foreign repos are additional codebases accessible to agents during task execution"
  @virtual_note "Project settings, foreign repositories and the branch/git card are not available for a virtual node: a vct:/// node owns no repository, it only hosts context (CONTEXT.md)."

  describe "task_configuration/1 for a virtual (`vct:///workspaces/<slug>`) node" do
    test "renders ONE honest note and none of the repository-bound controls" do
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

      assert [note] = Floki.find(doc, "#project-settings-virtual-node")
      assert Floki.attribute(note, "role") == ["status"]

      note_classes = note |> Floki.attribute("class") |> List.first() |> String.split()
      assert "text-sm" in note_classes
      assert "text-base-content/70" in note_classes
      assert Floki.text(note) =~ @virtual_note
      assert Floki.text(note) =~ "vct:///"

      # The genesis.toml project settings, the branch/git card and the
      # foreign-repo editor are NOT shown as if they applied.
      assert Floki.find(doc, "#workbench-task-settings") == []
      assert Floki.find(doc, "#task-options") == []
      assert Floki.find(doc, "#task-advanced-options") == []
      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "form[phx-submit=save_foreign_repo]") == []
      assert Floki.find(doc, "#foreign-repo-path-input") == []
      assert Floki.find(doc, "input[name=starting_commit]") == []
      assert Floki.find(doc, "input[name=node_path]") == []

      # Nothing in this state can probe the `vct:` target: no path-autocomplete
      # or directory-picker hook ever renders against a point that owns no repo.
      assert Floki.find(doc, "[phx-hook]") == []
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
