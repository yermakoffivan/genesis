defmodule EvoDashWeb.WorkbenchProjects do
  @moduledoc """
  The sidebar's recent-WORKSPACE shortcut list — ONE row per workspace, never
  per repository and never per task.

  A row is a workspace POINT (`path: nil`): a workspace with several member
  repositories is still ONE row, and a repository link with no workspace
  produces NO row. At most five rows are listed (the cap lives in
  `EvoDashWeb.WorkbenchComponent`), so the block stays a short entry point
  rather than a second projects page.

  Every row carries a real edit `<button>` (never `display:none`) that opens
  the global project-settings dialog through its
  `data-workbench-project-window="settings"` marker, and the section renders
  ONE server-side, `hidden`-by-default right-click menu
  (`#workbench-project-menu`) regardless of the row count.

  `EvoDashWeb.WorkbenchComponent` owns the state, the cache and the async read;
  this module is presentation plus the pure row-shaping helpers.
  """

  use EvoDashWeb, :html

  alias EvoDashWeb.ProjectsLive.Workspace, as: ProjectsWorkspace
  alias EvoDashWeb.WorkbenchComponent

  @doc """
  The recency-ordered `{host, row}` shortcut entries: the host's workspace
  entries (newest first from the server registry), the active project point
  forced in when it has no row of its own, and the active flag per row.
  """
  def recent_projects(hosts, result, project, node_id) do
    entries =
      hosts
      |> Enum.filter(& &1.node)
      |> Enum.flat_map(fn host ->
        Enum.map(result[host.id] || [], &{host, workspace_row(host, &1, project, node_id)})
      end)

    entries
    |> Enum.sort_by(&recency_key/1)
    |> ensure_current_project(hosts, project, node_id)
  end

  def projects_section(assigns) do
    ~H"""
    <section
      id={@id}
      phx-hook="WorkbenchSection"
      class="workbench-projects sidebar-label"
      aria-label={gettext("Recent projects")}
      data-workbench-projects-loading={to_string(@loading)}
    >
      <div class="workbench-section-heading">
        <%!-- zh_CN: 最近项目 — 仅作为快捷入口，不列出每个项目的历史任务 --%>
        <span class="sidebar-label text-sm font-semibold">{gettext("Recent projects")}</span>
        <div class="workbench-project-actions">
          <.link
            navigate={
              WorkbenchComponent.navigation_path("/projects", @node_id,
                project: @project,
                wb_open: "1"
              )
            }
            id="workbench-recent-projects"
            title={gettext("Projects and workspaces")}
            aria-label={gettext("Projects and workspaces")}
          >
            <.icon name="hero-ellipsis-horizontal" class="size-4" />
          </.link>
          <button
            type="button"
            id="workbench-open-directory"
            data-workbench-project-window="open"
            title={gettext("Open Existing Project")}
            aria-label={gettext("Open Existing Project")}
          >
            <.icon name="hero-folder-open" class="size-4" />
          </button>
          <button
            type="button"
            id="workbench-new-project"
            data-workbench-attention={
              if @result != nil and @projects == [] and !@loading and !@project_load_failed?,
                do: "true"
            }
            data-workbench-project-window="create"
            title={gettext("Create New Project")}
            aria-label={gettext("Create New Project")}
          >
            <.icon name="hero-plus" class="size-4" />
          </button>
          <button
            :if={is_binary(@project)}
            type="button"
            id="workbench-project-settings"
            data-workbench-project-window="settings"
            data-workbench-project-point={@project}
            aria-label={gettext("Project settings")}
            title={gettext("Project settings")}
          >
            <.icon name="hero-adjustments-horizontal" class="size-4" />
          </button>
        </div>
      </div>
      <p :if={@loading and is_nil(@result)} class="workbench-hint">{gettext("Loading…")}</p>
      <p :if={@project_load_failed?} class="workbench-hint">{gettext("Could not load projects")}</p>
      <div :if={@projects != []} class="workbench-project-list">
        <div
          :for={{host, row} <- @projects}
          data-workbench-project-row
          data-workbench-project-members={to_string(row.members)}
          class="workbench-project-entry"
        >
          <div class="workbench-project-heading">
            <.link
              patch={if @patch_links, do: row.href}
              navigate={unless @patch_links, do: row.href}
              class={["workbench-row workbench-project-link", row.active && "is-current"]}
              aria-current={row.active && "page"}
              phx-mounted={JS.ignore_attributes(["class", "aria-current"])}
              title={project_title(row)}
              data-workbench-project={row.point}
              data-workbench-project-name={row.name}
              data-workbench-project-point={row.point}
              data-workbench-node={host.id || ""}
            >
              <.icon name="hero-folder" class="size-4 shrink-0 text-base-content/50" />
              <span class="workbench-project-name min-w-0 truncate">{row.name}</span>
              <span class="workbench-project-server" title={host.name}>{host.name}</span>
            </.link>
            <button
              type="button"
              class="workbench-project-edit"
              data-workbench-project-window="settings"
              data-workbench-project-point={row.point}
              data-workbench-project-name={row.name}
              data-workbench-node={host.id || ""}
              aria-label={gettext("Project settings")}
              title={gettext("Project settings")}
            >
              <.icon name="hero-pencil-square" class="size-4" />
            </button>
          </div>
        </div>
      </div>
      <%!-- ONE menu, always rendered: a JS-opened context menu never depends on
      the row count (or on a load having finished). --%>
      <div
        id="workbench-project-menu"
        class="workbench-project-menu"
        role="menu"
        hidden
        aria-label={gettext("Project actions")}
      >
        <%!-- zh_CN: 项目设置 — 打开同一个全局项目设置对话框 --%>
        <button type="button" role="menuitem" data-workbench-project-menu-action="settings">
          {gettext("Project settings…")}
        </button>
        <a role="menuitem" href="#" data-workbench-project-menu-action="open">{gettext("Open")}</a>
      </div>
    </section>
    """
  end

  # -- row shapes -----------------------------------------------------------

  # ONE flat workspace entry → ONE row. Every key is read through `Map.get/2`
  # (atom OR string keys, per the registry contract) and `point` — never an OS
  # path — is the row's identity and its `/projects` destination.
  defp workspace_row(host, entry, project, node_id) do
    point = Map.get(entry, :point) || Map.get(entry, "point")

    %{
      point: point,
      name: ProjectsWorkspace.display_name(entry, point),
      members: length(ProjectsWorkspace.members(entry)),
      href: WorkbenchComponent.navigation_path("/projects", host.id, project: point),
      active: host.id == node_id and point == project
    }
  end

  # A workspace entry carries NO timestamp, so every key is the "unknown last"
  # key: the stable sort preserves the registry's newest-first order per host
  # while `Enum.flat_map` interleaves the hosts.
  defp recency_key({_host, _row}), do: {1, 0}

  defp ensure_current_project(entries, _hosts, project, _node_id) when not is_binary(project),
    do: entries

  defp ensure_current_project(entries, hosts, project, node_id) do
    if Enum.any?(entries, fn {_host, row} -> row.point == project end) do
      entries
    else
      host = Enum.find(hosts, &(&1.id == node_id)) || %{id: node_id, name: nil, node: nil}
      [{host, workspace_row(host, %{point: project}, project, node_id)} | entries]
    end
  end

  # A workspace point is the canonical identity (a workspace has no repository
  # path of its own), so it is also the row's tooltip.
  defp project_title(row) when is_map(row) do
    Map.get(row, :point) || Map.get(row, "point")
  end
end
