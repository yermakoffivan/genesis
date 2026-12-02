defmodule EvoDashWeb.HomeLive.WorkspaceComponent do
  @moduledoc false
  use EvoDashWeb, :html
  alias EvoDashWeb.HomeLive.Workspace

  def selector(assigns) do
    assigns =
      assigns
      |> assign_new(:workspace, fn -> nil end)
      |> assign_new(:workspace_open, fn -> false end)
      |> assign_new(:workspace_path, fn -> "" end)
      |> assign_new(:workspace_projects, fn -> [] end)
      |> assign_new(:workspace_workspaces, fn -> [] end)
      |> assign_new(:workspace_expanded, fn -> MapSet.new() end)
      |> assign_new(:workspace_loading, fn -> false end)
      |> assign_new(:workspace_error, fn -> nil end)

    assigns = assign(assigns, :workspace_locked, Workspace.locked?(assigns))

    assigns =
      assign(
        assigns,
        :workspace_form,
        to_form(%{"path" => assigns.workspace_path}, as: :workspace)
      )

    ~H"""
    <div id="assistant-workspace" class="assistant-project-control">
      <button
        id="workspace-toggle"
        type="button"
        phx-click="workspace_toggle"
        aria-expanded={to_string(@workspace_open)}
        aria-controls="workspace-panel"
        aria-haspopup="dialog"
        disabled={@workspace_locked}
        title={
          if @workspace_locked,
            do: gettext("Workspace locked while replying"),
            else: @workspace && @workspace.path
        }
        class="assistant-context-button"
      >
        <.icon name="hero-folder" class="size-4" />
        <span class="truncate">{if @workspace, do: @workspace.name, else: gettext("Select workspace")}</span>
        <.icon name="hero-chevron-down" class="size-3" />
      </button>
      <div
        id="workspace-panel"
        role="dialog"
        aria-label={gettext("Select workspace")}
        phx-hook="MotionPanel"
        data-motion-want={to_string(@workspace_open)}
        hidden={!@workspace_open}
        phx-click-away={JS.push("workspace_close") |> JS.focus(to: "#workspace-toggle")}
        phx-window-keydown={
          if @workspace_open, do: JS.push("workspace_close") |> JS.focus(to: "#workspace-toggle")
        }
        phx-key="Escape"
        class="motion-panel assistant-menu-panel assistant-project-panel"
      >
        <div
          id="workspace-recent"
          class="assistant-project-recent"
          tabindex="-1"
          data-motion-focus="true"
        >
          <p class="assistant-menu-label">{gettext("Recent projects")}</p>
          <p :if={@workspace_loading && @workspace_projects == []} class="assistant-project-path">
            {gettext("Loading…")}
          </p>
          <p
            :if={!@workspace_loading && @workspace_projects == [] && !@workspace_error}
            class="assistant-project-path"
          >
            {gettext("No recent projects")}
          </p>
          <div :if={@workspace_projects != []} class="assistant-project-recent-list">
            <button
              :for={project <- @workspace_projects}
              type="button"
              phx-click="workspace_select"
              phx-value-path={project.path}
              disabled={@workspace_locked or @workspace_loading}
              title={project.path}
              class="assistant-menu-item"
            >
              <.icon name="hero-folder" class="size-4" />
              <span class="truncate">{project.name || project.path}</span>
            </button>
          </div>
        </div>
        <button
          id="workspace-browse"
          type="button"
          data-workbench-project-window="select"
          disabled={@workspace_locked or @workspace_loading}
          class="assistant-menu-item"
        >
          <.icon name="hero-folder-open" class="size-4" />
          {gettext("Browse folders")}
        </button>
        <div :if={@workspace} id="workspace-current" class="assistant-project-current">
          <p class="assistant-menu-label">{current_label(@workspace)}</p>
          <p id="workspace-current-path" class="assistant-project-path">{@workspace.path}</p>
          <p
            :if={@workspace.kind == :workspace and not Workspace.empty_workspace?(@workspace)}
            id="workspace-current-readonly"
            class="assistant-project-path"
          >
            <span class="font-medium">{gettext("Read-only")}</span>
            <%!-- zh_CN: 只读说明——此对话可以读取工作区的成员仓库，但不能修改它们；任何修改都要通过启动任务来完成 --%>{gettext(
              "This conversation reads the workspace's member repositories. Start a task to make changes."
            )}
          </p>
          <p
            :if={Workspace.empty_workspace?(@workspace)}
            id="workspace-current-empty"
            role="status"
            class="assistant-project-path"
          >
            <%!-- zh_CN: 空工作区提示——该工作区没有可解析的成员仓库，因此无法开始对话 --%>{gettext(
              "This workspace has no resolvable member repository, so a conversation cannot read it. Add a member on the Projects page."
            )}
          </p>
          <ul
            :if={@workspace.missing != []}
            id="workspace-current-missing"
            class="assistant-project-path"
          >
            <li :for={ref <- @workspace.missing}>
              {Workspace.member_label(ref)} — {gettext("missing on this node")}
            </li>
          </ul>
          <button
            id="workspace-clear"
            type="button"
            phx-click="workspace_clear"
            disabled={@workspace_locked or @workspace_loading}
            class="assistant-menu-item"
          >{clear_label(@workspace)}</button>
        </div>
        <div
          :if={@workspace_workspaces != []}
          id="workspace-workspaces"
          class="assistant-project-recent"
        >
          <p class="assistant-menu-label">{gettext("Workspaces")}</p>
          <div
            :for={entry <- @workspace_workspaces}
            id={"workspace-ws-" <> dom_id(entry.workspace.point)}
            data-workspace-point={entry.workspace.point}
            class="border-t border-base-200 py-1 first:border-0 first:py-0"
          >
            <div class="flex items-center gap-1">
              <button
                type="button"
                phx-click="workspace_pick"
                phx-value-point={entry.workspace.point}
                disabled={@workspace_locked or @workspace_loading}
                title={
                  gettext(
                    "Open this workspace: its member repositories are this conversation's read scope"
                  )
                }
                class="assistant-menu-item min-w-0 flex-1"
              >
                <.icon name="hero-rectangle-stack" class="size-4" />
                <span class="truncate">{entry.workspace.name}</span>
                <span class="shrink-0 text-xs text-base-content/60">
                  <%!-- zh_CN: 成员仓库数量 —— 工作区下已解析的成员仓库数，不是项目数 --%>{ngettext(
                    "%{count} repository",
                    "%{count} repositories",
                    length(entry.members),
                    count: length(entry.members)
                  )}
                </span>
                <span
                  :if={entry.missing != []}
                  class="shrink-0 text-xs text-warning"
                  title={Enum.map_join(entry.missing, ", ", &Workspace.member_label/1)}
                >{gettext("missing")}</span>
              </button>
              <button
                type="button"
                phx-click="workspace_expand"
                phx-value-point={entry.workspace.point}
                aria-expanded={to_string(expanded?(@workspace_expanded, entry.workspace.point))}
                aria-controls={"workspace-ws-members-" <> dom_id(entry.workspace.point)}
                title={gettext("Show repositories")}
                class="assistant-menu-item shrink-0"
              >
                <.icon
                  name={
                    if expanded?(@workspace_expanded, entry.workspace.point),
                      do: "hero-chevron-up",
                      else: "hero-chevron-down"
                  }
                  class="size-4"
                />
              </button>
            </div>
            <ul
              :if={expanded?(@workspace_expanded, entry.workspace.point)}
              id={"workspace-ws-members-" <> dom_id(entry.workspace.point)}
              class="assistant-project-recent"
            >
              <li :for={member <- entry.members} data-member-id={member[:id]} class="py-0.5">
                <button
                  type="button"
                  phx-click="workspace_select"
                  phx-value-path={member.path}
                  disabled={@workspace_locked or @workspace_loading}
                  title={member.path}
                  class="assistant-menu-item w-full"
                >
                  <.icon name="hero-folder" class="size-4" />
                  <span class="truncate">{member.name || member.path}</span>
                  <span :if={member[:role]} class="shrink-0 text-xs text-base-content/60">
                    {member_role(member[:role])}
                  </span>
                </button>
                <p class="assistant-project-path truncate pl-6" title={member.path}>
                  {member.path}
                </p>
              </li>
              <li :for={ref <- entry.missing} class="assistant-project-path">
                {Workspace.member_label(ref)} — {gettext("missing on this node")}
              </li>
            </ul>
          </div>
        </div>
        <details
          id="workspace-manual"
          phx-mounted={JS.ignore_attributes("open")}
          class="assistant-project-manual"
        >
          <summary>{gettext("Enter a path")}</summary>
          <.form
            for={@workspace_form}
            id="workspace-form"
            phx-change="workspace_path"
            phx-submit="workspace_open"
            class="assistant-project-form"
          >
            <.input
              field={@workspace_form[:path]}
              id="workspace-path"
              type="text"
              placeholder={gettext("Full directory path")}
              aria-label={gettext("Project directory")}
              disabled={@workspace_locked or @workspace_loading}
              class="assistant-path-input"
            />
            <button
              id="workspace-open"
              type="submit"
              disabled={@workspace_locked or @workspace_loading}
              class="assistant-menu-submit"
            >{if @workspace_loading, do: gettext("Loading…"), else: gettext("Select workspace")}</button>
          </.form>
        </details>
        <p :if={@workspace_error} id="workspace-error" role="alert" class="assistant-compose-error">
          {@workspace_error}
        </p>
      </div>
    </div>
    """
  end

  # A workspace selection is labelled by the workspace itself: ONE project unit
  # with an editable name, not the member repository it reads through.
  defp current_label(%{kind: :workspace, name: name}),
    do: gettext("Workspace %{workspace}", workspace: name)

  defp current_label(_workspace), do: gettext("Current project")

  # The clear action names the unit it drops: a workspace selection clears a
  # workspace, a single member repository selection clears a project.
  defp clear_label(%{kind: :workspace}), do: gettext("Clear workspace")
  defp clear_label(_workspace), do: gettext("Clear project")

  # zh_CN: 成员角色标签, primary 表示工作区的主仓库
  defp member_role("primary"), do: gettext("primary")
  # zh_CN: 成员角色标签, member 表示工作区的其他成员仓库
  defp member_role("member"), do: gettext("member")
  defp member_role(role) when is_binary(role), do: role
  defp member_role(_role), do: ""

  defp expanded?(%MapSet{} = expanded, point), do: MapSet.member?(expanded, point)
  defp expanded?(_expanded, _point), do: false

  # DOM-safe point spelling: no atom creation, no escaping surprises.
  defp dom_id(point) when is_binary(point),
    do: String.replace(point, ~r/[^A-Za-z0-9_-]+/, "-")

  defp dom_id(_point), do: "unknown"
end
