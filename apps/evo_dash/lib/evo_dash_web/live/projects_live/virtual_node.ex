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
    * `maybe_activate/2` is the `handle_params/3` entry point: it activates the
      point only when the URL selection IS a workspace point, and is a no-op
      for an already-active selection.
    * `open_workspace/2` and `open_member/2` are the two SELECTION opens: a
      palette workspace row becomes its own overview URL (the point), and an
      overview member row becomes that member PROJECT's overview URL. Both
      accept only a value that is already part of the LOADED data — client
      input is never trusted, never expanded into a path, never an atom.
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
  import Phoenix.LiveView, only: [push_patch: 2]

  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.Helpers
  alias EvoDashWeb.WorkbenchComponent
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

  @doc """
  Activates `project_path` when it names a VCT WORKSPACE point.

  The `handle_params/3` entry point: an already-active point is a no-op (a
  repeated navigation never re-assigns the selection) and any other value — a
  real OS path, nil, garbage — returns the socket unchanged.
  """
  @spec maybe_activate(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def maybe_activate(socket, project_path) do
    if DraftScope.workspace_point?(project_path) do
      if socket.assigns[:active_project_path] == project_path,
        do: socket,
        else: activate(socket, project_path)
    else
      socket
    end
  end

  @doc """
  Opens ONE workspace point as a READ-ONLY VIRTUAL NODE (the palette's
  Workspaces row).

  Only a point already present in the LOADED `:workspaces` list is accepted, so
  a crafted payload can never navigate anywhere; the `push_patch` makes the
  point the `?project=` value, which `maybe_activate/2` turns into the active
  selection on the resulting `handle_params/3`.
  """
  @spec open_workspace(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def open_workspace(socket, point) when is_binary(point) do
    loaded = socket.assigns[:workspaces] || []

    if Enum.any?(loaded, fn
         %{workspace: %{point: ^point}} -> true
         _ -> false
       end) do
      navigate(socket, point)
    else
      socket
    end
  end

  def open_workspace(socket, _point), do: socket

  @doc """
  Opens ONE workspace member as its own PROJECT (the overview's member row).

  Only an exact path from the loaded member options is accepted — never
  `Path.expand`, never an atom conversion of client input.
  """
  @spec open_member(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def open_member(socket, path) when is_binary(path) do
    allowed = Overview.member_options(Overview.workspace_scope(socket.assigns))

    if Enum.any?(allowed, &(&1.path == path)) do
      navigate(socket, path)
    else
      socket
    end
  end

  def open_member(socket, _path), do: socket

  # The `/projects` overview URL of ONE selection value, built through
  # `WorkbenchComponent.navigation_path/3` so a remote context carries `&node=`.
  defp navigate(socket, value) do
    push_patch(socket,
      to:
        WorkbenchComponent.navigation_path(
          "/projects",
          socket.assigns[:current_node_id],
          project: value
        )
    )
  end
end
