defmodule EvoDashWeb.WorkbenchProjects do
  @moduledoc """
  The sidebar's recent-WORKSPACE shortcut list — ONE row per workspace, never
  per repository and never per task.

  A row is a workspace POINT (`path: nil`): a workspace with several member
  repositories is still ONE row, and a repository link with no workspace
  produces NO row. At most five rows are listed (the cap lives in
  `EvoDashWeb.WorkbenchComponent`), so the block stays a short entry point
  rather than a second projects page.

  The section's current-workspace settings action and each workspace row's
  edit link point to the dedicated settings page with that workspace's point
  and node. The section also renders ONE hidden-by-default right-click menu
  (`#workbench-project-menu`) regardless of the row count.

  `EvoDashWeb.WorkbenchComponent` owns the state, the cache and the async read;
  this module is presentation plus the pure row-shaping helpers.

  The workbench TOP BAR's recent-projects quick switcher
  (`EvoDashWeb.WorkbenchTopBar`) is the same read and the same rows, only with
  its own cap and its own href option (`wb_open: true`) — it never forks the
  shaping.
  """

  use EvoDashWeb, :html

  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.Workspace, as: ProjectsWorkspace
  alias EvoDashWeb.WorkbenchComponent

  @doc """
  The recency-ordered `{host, row}` shortcut entries: the host's workspace
  entries (newest first from the server registry), the active project point
  forced in when it has no row of its own, and the active flag per row.

  `recent_projects/4` is the SIDEBAR shape: a row's href is the plain
  `/projects` shortcut. `recent_projects/5` takes the row options of another
  surface of the SAME read — `wb_open: true` makes every href open the project
  straight away (the workbench top bar's quick switcher), never a hand-built
  URL.
  """
  def recent_projects(hosts, result, project, node_id),
    do: recent_projects(hosts, result, project, node_id, [])

  def recent_projects(hosts, result, project, node_id, opts) do
    entries =
      hosts
      |> Enum.filter(& &1.node)
      |> Enum.flat_map(fn host ->
        Enum.map(
          result[host.id] || [],
          &{host, workspace_row(host, &1, project, node_id, opts)}
        )
      end)

    entries
    |> Enum.sort_by(&recency_key/1)
    |> ensure_current_project(hosts, project, node_id, opts)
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
          <.link
            :if={DraftScope.workspace_point?(@project)}
            patch={if @patch_links, do: project_settings_href(@node_id, @project)}
            navigate={unless @patch_links, do: project_settings_href(@node_id, @project)}
            id="workbench-project-settings"
            data-workbench-project-point={@project}
            data-workbench-node={@node_id || ""}
            aria-label={gettext("Project settings")}
            title={gettext("Project settings")}
          >
            <.icon name="hero-adjustments-horizontal" class="size-4" />
          </.link>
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
            <.link
              :if={DraftScope.workspace_point?(row.point)}
              patch={if @patch_links, do: project_settings_href(host.id, row.point)}
              navigate={unless @patch_links, do: project_settings_href(host.id, row.point)}
              class="workbench-project-edit"
              data-workbench-project-point={row.point}
              data-workbench-project-name={row.name}
              data-workbench-node={host.id || ""}
              aria-label={gettext("Project settings")}
              title={gettext("Project settings")}
            >
              <.icon name="hero-pencil-square" class="size-4" />
            </.link>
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
        <%!-- The hook copies the selected row's settings link, including its
        LiveView navigation attributes. --%>
        <a role="menuitem" href="#" data-workbench-project-menu-action="settings">
          {gettext("Project settings…")}
        </a>
        <a role="menuitem" href="#" data-workbench-project-menu-action="open">{gettext("Open")}</a>
      </div>
    </section>
    """
  end

  defp project_settings_href(node_id, point) do
    WorkbenchComponent.navigation_path("/projects/settings", node_id, project: point)
  end

  # -- row shapes -----------------------------------------------------------

  # ONE flat workspace entry → ONE row. Every key is read through `Map.get/2`
  # (atom OR string keys, per the registry contract) and `point` — never an OS
  # path — is the row's identity and its `/projects` destination. `opts` select
  # the SURFACE's href (`wb_open: true` opens the project on arrival), never a
  # different row shape.
  @doc """
  The one row view model of a workspace shortcut (`point`, `name`, `repo`,
  `members`, `href`, `active`).
  """
  def workspace_row(host, entry, project, node_id, opts \\ []) do
    point = Map.get(entry, :point) || Map.get(entry, "point")

    %{
      point: point,
      name: ProjectsWorkspace.display_name(entry, point),
      repo: repo_name(entry),
      members: length(ProjectsWorkspace.members(entry)),
      href: project_href(host, point, opts),
      active: host.id == node_id and point == project
    }
  end

  # The row's `/projects` destination. The surface decides whether the page
  # should open the workspace straight away (`wb_open=1` — the top bar's quick
  # switcher) or land on the overview (the sidebar's plain shortcut), so the
  # parameter is threaded in rather than assumed.
  defp project_href(host, point, opts) do
    params =
      if Keyword.get(opts, :wb_open), do: [project: point, wb_open: "1"], else: [project: point]

    WorkbenchComponent.navigation_path("/projects", host.id, params)
  end

  # The PRIMARY member repository's name: the muted mono label under the
  # workspace name, so two workspaces with the same display name stay
  # distinguishable. The member's own `name` wins; a nameless member falls back
  # to its repository path's basename, and no member at all stays nil.
  defp repo_name(entry) do
    case nonblank(member_name(ProjectsWorkspace.primary_member(entry))) do
      nil ->
        case nonblank(ProjectsWorkspace.primary_path(entry)) do
          nil -> nil
          path -> Path.basename(path)
        end

      name ->
        name
    end
  end

  defp member_name(member) when is_map(member),
    do: Map.get(member, :name) || Map.get(member, "name")

  defp member_name(_member), do: nil

  defp nonblank(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp nonblank(_value), do: nil

  # A workspace entry carries NO timestamp, so every key is the "unknown last"
  # key: the stable sort preserves the registry's newest-first order per host
  # while `Enum.flat_map` interleaves the hosts.
  defp recency_key({_host, _row}), do: {1, 0}

  # The forced current row is shaped by the SAME `workspace_row/5` (and the same
  # surface options), so it can never disagree with the registry rows.
  defp ensure_current_project(entries, _hosts, project, _node_id, _opts)
       when not is_binary(project),
       do: entries

  defp ensure_current_project(entries, hosts, project, node_id, opts) do
    if Enum.any?(entries, fn {_host, row} -> row.point == project end) do
      entries
    else
      host = Enum.find(hosts, &(&1.id == node_id)) || %{id: node_id, name: nil, node: nil}
      [{host, workspace_row(host, %{point: project}, project, node_id, opts)} | entries]
    end
  end

  # A workspace point is the canonical identity (a workspace has no repository
  # path of its own), so it is also the row's tooltip.
  defp project_title(row) when is_map(row) do
    Map.get(row, :point) || Map.get(row, "point")
  end
end
