defmodule EvoDashWeb.ProjectComponents do
  @moduledoc """
  Project selection and settings components for the dashboard.

  A project IS a workspace (`docs/workspace-model.md` §1): one immutable
  `slug`, one editable display `name`, an optional `description` and an
  ORDERED member list of git repositories behind ONE project point
  (`vct:///workspaces/<slug>`), executed as ONE agent scope.

  `project_omnibox/1` renders a **Command Palette** (like VS Code Cmd+K,
  Spotlight, Raycast): a clickable trigger showing the active project that
  opens a centered modal overlay with a search-filtered list of the node's
  WORKSPACES (the flat entry maps from `EvoGit.VCT.workspace_entries/1,2`),
  an "Open by Path" action and a "Create New Project" action.
  Keyboard-first: search auto-focuses, arrow keys navigate, Enter activates,
  Escape closes.
  There is no separate repo-link project list and no separate read-only
  "Workspaces" section any more — ONE list, ONE row per project.

  `project_settings_panel/1`, `project_settings_tab/1` and
  `project_settings_body/1` are the project SETTINGS components: the editable
  display name/description, the permanent point and the ordered member
  repository editor, followed by the primary member's `genesis.toml` status,
  worktree init script and dev commands.

  The palette bodies live in `EvoDashWeb.ProjectComponents.Palette` and the
  settings surface in `EvoDashWeb.ProjectComponents.ProjectSettings`; the pure
  workspace-entry readers are `EvoDashWeb.ProjectComponents.Workspace`. The
  public names below are kept for every existing call site.
  """
  use EvoDashWeb, :html

  alias EvoDashWeb.ProjectComponents.Palette
  alias EvoDashWeb.ProjectComponents.ProjectSettings
  alias EvoDashWeb.ProjectComponents.Workspace

  defdelegate filter_projects(entries, search), to: Palette
  defdelegate project_link_identity(assigns), to: ProjectSettings, as: :link_identity
  defdelegate project_settings_tab(assigns), to: ProjectSettings, as: :tab
  defdelegate project_settings_body(assigns), to: ProjectSettings, as: :body
  defdelegate project_settings_panel(assigns), to: ProjectSettings, as: :panel

  # ---------------------------------------------------------------------------
  # project_omnibox/1 — Command Palette trigger + overlay
  # ---------------------------------------------------------------------------

  attr(:active_project, :map, default: nil)
  attr(:projects, :list, default: [])
  attr(:show_trigger, :boolean, default: true)
  attr(:palette_open, :boolean, default: false)
  attr(:palette_search, :string, default: "")

  attr(:palette_mode, :atom,
    values: [:menu, :open_path, :new_project],
    default: :menu
  )

  attr(:palette_selected_index, :integer, default: 0)
  attr(:path_suggestions, :list, default: [])
  attr(:tauri_detected, :boolean, default: false)
  attr(:platform, :string, default: "linux")
  attr(:remote, :boolean, default: false)

  def project_omnibox(assigns) do
    ~H"""
    <%!-- `projects_live.ex` gates this WHOLE component behind `:if`, so the node
         a patch removes is this wrapper — the backdrop/overlay `phx-remove`
         attributes below can never fire on their own. The wrapper therefore
         carries the exit itself, which fades backdrop + overlay as ONE unit.
         End class is `opacity-0`, deliberately NOT `motion-exit-hidden`: that
         one sets a transform, and ANY transform here would re-base the two
         `position: fixed` children onto this zero-height box (see
         components/CONTEXT.md "Overlay paint"). Fade only, no transform. --%>
    <div
      id="project-omnibox"
      phx-remove={JS.hide(transition: {"motion-exit-fade", "motion-exit-visible", "opacity-0"})}
    >
      <button
        :if={@show_trigger}
        type="button"
        phx-click="open_project_palette"
        class="project-palette-trigger flex items-center gap-2 w-full min-w-0 bg-base-200/50 hover:bg-base-200 rounded-lg px-4 py-2 cursor-pointer transition-colors text-left"
      >
        <%= if @active_project do %>
          <.icon name="hero-folder" class="size-4 text-primary-standalone shrink-0" />
          <span class="project-palette-name text-base font-bold text-base-content truncate leading-tight">
            {active_project_name(@active_project)}
          </span>
          <%= if secondary = active_project_secondary(@active_project, @projects) do %>
            <span
              class="project-palette-path text-sm text-base-content/80 truncate hidden md:inline"
              title={secondary}
            >
              {secondary}
            </span>
          <% end %>
        <% else %>
          <.icon name="hero-folder-open" class="size-4 text-base-content/60 shrink-0" />
          <span class="text-base text-base-content/80 truncate">
            {gettext("Open a project...")}
          </span>
        <% end %>
        <.icon name="hero-chevron-down" class="size-3.5 text-base-content/60 shrink-0 ml-auto" />
      </button>

      <%= if @palette_open do %>
        <!-- Backdrop (click-outside to close) -->
        <div class="project-palette-backdrop" phx-click="close_project_palette"></div>

        <!-- Palette overlay -->
        <div
          id="project-palette"
          class="project-palette-overlay"
          phx-keydown="palette_keydown"
          phx-click-away="close_project_palette"
        >
          <%!-- Re-keyed per mode: switching modes mounts a fresh element, which
               replays the shared entrance animation. The wrapper keeps the
               flex column contract the overlay's scroll list depends on. --%>
          <div
            id={"palette-body-" <> to_string(@palette_mode)}
            class="wizard-step-enter flex min-h-0 flex-1 flex-col"
          >
            <%= case @palette_mode do %>
              <% :menu -> %>
                <Palette.menu
                  projects={@projects}
                  palette_search={@palette_search}
                  palette_selected_index={@palette_selected_index}
                  remote={@remote}
                />
              <% :open_path -> %>
                <Palette.open_path
                  path_suggestions={@path_suggestions}
                  tauri_detected={@tauri_detected}
                  remote={@remote}
                />
              <% :new_project -> %>
                <Palette.new_project
                  path_suggestions={@path_suggestions}
                  tauri_detected={@tauri_detected}
                  remote={@remote}
                />
            <% end %>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  # The trigger's primary label: the workspace display name (never a path or a
  # point).
  defp active_project_name(project) do
    Workspace.name(project) || Map.get(project, :name) || Map.get(project, "name")
  end

  # The trigger's secondary line: the SAME identity a palette row shows — the
  # description, else the ordered member names/ids — resolved from the loaded
  # entry the `projects` list holds for this selection's point. Never a
  # repository path and never a point, and never invented when the entry
  # carries neither description nor members.
  defp active_project_secondary(active_project, projects) do
    entry = matching_project(projects, active_project) || active_project

    Workspace.secondary(entry)
  end

  defp matching_project(projects, active_project) when is_list(projects) do
    point = project_point(active_project)

    if is_binary(point) do
      Enum.find(projects, fn
        %{} = candidate -> project_point(candidate) == point
        _ -> false
      end)
    end
  end

  defp matching_project(_projects, _active_project), do: nil

  defp project_point(project) when is_map(project) do
    Map.get(project, :point) || Map.get(project, "point")
  end

  defp project_point(_project), do: nil
end
