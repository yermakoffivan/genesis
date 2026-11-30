defmodule EvoDashWeb.ProjectsLive.VirtualNode do
  @moduledoc """
  The PANEL-side activation of a VCT WORKSPACE point as an EXECUTABLE but
  READ-ONLY VIRTUAL NODE.

  A workspace point (`vct:///workspaces/<slug>`) IS the execution path: the
  core rewrites it to the workspace's physical directory and runs the task
  there with every linked member as a symlink — no worktree, no branch, no
  merge, and no code is written (only the node's own context may evolve).

  ## Contract

    * `activate/2` assigns the workspace as the page's active selection
      (`active_project` carries the POINT as its `path` plus
      `virtual_node?: true`, `active_project_path` is the point, the task mode
      is the evolve family) and resets everything that describes a real
      checkout: no project config, no worktree script, no commands, no foreign
      repos and no GitHub state — none of it exists for a virtual node.
    * Nothing is read here: no `File`, no `ProjectConfig`, no `ProjectGit`, no
      mode detection and no node RPC. This is pure socket assignment, so a
      blank or non-binary point simply returns the socket UNCHANGED.
    * `overview_workspace_point` (the overview's selection token) is assigned
      by `handle_params/3`, never here — this module mints no other assigns.

  The display slug comes from `EvoDashWeb.ProjectsLive.Overview.workspace_slug/1`,
  the ONE slug rule in this node, so the overview title and the active-project
  name can never disagree.
  """

  import Phoenix.Component, only: [assign: 2]

  alias EvoDashWeb.Helpers
  alias EvoDashWeb.ProjectsLive.{GitHub, Overview}

  @doc """
  Activates `point` as the page's virtual-node selection.

  A non-binary or blank point returns the socket unchanged.
  """
  @spec activate(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def activate(socket, point) when is_binary(point) and point != "" do
    slug = Overview.workspace_slug(point)
    mode = "evolve_simple"

    assign(socket, %{
      active_project: %{path: point, name: slug, point: point, virtual_node?: true},
      active_project_path: point,
      task_mode: mode,
      task_mode_info: Helpers.mode_info_message(mode),
      project_config: nil,
      project_config_mtime: nil,
      worktree_script: nil,
      commands: %{},
      foreign_repos: [],
      show_add_foreign_repo_form: false,
      show_project_settings: false,
      project_palette_open: false,
      palette_mode: :menu,
      palette_search: "",
      palette_selected_index: 0,
      github_status: nil,
      github_modal_open: false,
      github_issues: GitHub.idle_issues(),
      github_fixing: nil
    })
  end

  def activate(socket, _point), do: socket
end
