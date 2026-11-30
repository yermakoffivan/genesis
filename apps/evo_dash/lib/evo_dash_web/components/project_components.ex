defmodule EvoDashWeb.ProjectComponents do
  @moduledoc """
  Project selection and settings components for the dashboard.

  `project_omnibox/1` renders a **Command Palette** (like VS Code Cmd+K,
  Spotlight, Raycast): a clickable trigger showing the active project that
  opens a centered modal overlay with a search-filtered list of the VCT
  project registry (`%EvoGit.VCT.Link{}` entries), an "Open by Path" action,
  and a "Create New Project" action.
  Keyboard-first: search auto-focuses, arrow keys navigate, Enter activates,
  Escape closes.

  `project_settings_panel/1`, `project_settings_tab/1`, and the private
  `project_settings_body/1p` (genesis.toml status, worktree script, dev
  commands, foreign repos) are the project SETTINGS components used by
  the Configure dropdown.
  """
  use EvoDashWeb, :html
  alias EvoGit.Core.ForeignRepo

  # ---------------------------------------------------------------------------
  # filter_projects/2 — Public helper used by both the component (rendering
  # the filtered list) and ProjectsLive (keyboard navigation index math).
  # ---------------------------------------------------------------------------

  @doc """
  Filters `projects` by a search query, matching against the link's display
  `name`, its OS `path` AND its VCT `point` (case-insensitive substring
  match). The VCT point is optional (`nil` for an unmapped entry).
  Returns the full list when the query is empty.
  """
  def filter_projects(projects, search) do
    query =
      search
      |> to_string()
      |> String.trim()
      |> String.downcase()

    if query == "" do
      projects
    else
      Enum.filter(projects, fn project ->
        name = (Map.get(project, :name) || "") |> String.downcase()
        path = (Map.get(project, :path) || "") |> String.downcase()
        point = (Map.get(project, :point) || "") |> String.downcase()

        String.contains?(name, query) or String.contains?(path, query) or
          String.contains?(point, query)
      end)
    end
  end

  # The user-visible project identity: the link's friendly display name,
  # falling back to the VCT point and then the OS path when name is nil/blank.
  defp display_name(project) do
    name = Map.get(project, :name)
    point = Map.get(project, :point)

    cond do
      is_binary(name) and String.trim(name) != "" -> name
      is_binary(point) and String.trim(point) != "" -> point
      true -> Map.get(project, :path)
    end
  end

  # ---------------------------------------------------------------------------
  # project_omnibox/1 — Command Palette trigger + overlay
  # ---------------------------------------------------------------------------

  attr(:active_project, :map, default: nil)
  attr(:projects, :list, default: [])
  attr(:show_trigger, :boolean, default: true)
  attr(:palette_open, :boolean, default: false)
  attr(:palette_search, :string, default: "")

  attr(:palette_mode, :atom,
    values: [:menu, :open_path, :new_project, :new_workspace],
    default: :menu
  )

  attr(:palette_selected_index, :integer, default: 0)
  attr(:path_suggestions, :list, default: [])
  attr(:tauri_detected, :boolean, default: false)
  attr(:platform, :string, default: "linux")
  attr(:remote, :boolean, default: false)
  # VCT WORKSPACE view maps (`%{workspace: link, resolved: [link], missing:
  # [ref], nested: [ref]}`), the currently expanded workspace points, and the
  # ordered member refs already chosen in the New Workspace form.
  attr(:workspaces, :list, default: [])
  attr(:expanded_workspaces, :list, default: [])
  attr(:new_workspace_members, :list, default: [])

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
          <% display_project =
            Enum.find(@projects, &(Map.get(&1, :path) == @active_project.path)) || @active_project %>
          <.icon name="hero-folder" class="size-4 text-primary-standalone shrink-0" />
          <span class="project-palette-name text-base font-bold text-base-content truncate leading-tight">
            {display_name(display_project)}
          </span>
          <span
            class="project-palette-path text-sm text-base-content/80 font-mono truncate hidden md:inline"
            title={@active_project.path}
          >
            {@active_project.path}
          </span>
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
                <.palette_menu
                  projects={@projects}
                  palette_search={@palette_search}
                  palette_selected_index={@palette_selected_index}
                  remote={@remote}
                  workspaces={@workspaces}
                  expanded_workspaces={@expanded_workspaces}
                />
              <% :open_path -> %>
                <.palette_open_path
                  path_suggestions={@path_suggestions}
                  tauri_detected={@tauri_detected}
                  remote={@remote}
                />
              <% :new_project -> %>
                <.palette_new_project
                  path_suggestions={@path_suggestions}
                  tauri_detected={@tauri_detected}
                  remote={@remote}
                />
              <% :new_workspace -> %>
                <.palette_new_workspace
                  projects={@projects}
                  new_workspace_members={@new_workspace_members}
                />
            <% end %>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # palette_menu/1 — Search input + filtered projects + actions + workspaces
  # ---------------------------------------------------------------------------

  attr(:projects, :list, default: [])
  attr(:palette_search, :string, default: "")
  attr(:palette_selected_index, :integer, default: 0)
  attr(:remote, :boolean, default: false)
  attr(:workspaces, :list, default: [])
  attr(:expanded_workspaces, :list, default: [])

  defp palette_menu(assigns) do
    # Everything the template reads is computed ONCE here — the filter, the
    # keyboard index math and the workspace view models (see `workspace_rows/2`).
    filtered = filter_projects(assigns.projects, assigns.palette_search)
    action_base = length(filtered)

    # The workspace action sits AFTER the existing actions, so the keyboard
    # index math stays `action_base` + a fixed offset: locally Open by Path,
    # Create New Project, New Workspace (indices +0/+1/+2); on a remote node
    # Create New Project is hidden, so New Workspace is +1.
    new_workspace_index = action_base + if assigns.remote, do: 1, else: 2

    assigns =
      assigns
      |> assign(:filtered_projects, filtered)
      |> assign(:action_base, action_base)
      |> assign(:new_workspace_index, new_workspace_index)
      |> assign(:workspace_view, workspace_rows(assigns.workspaces, assigns.expanded_workspaces))

    ~H"""
    <!-- Search input -->
    <div class="p-3 border-b border-base-200">
      <div class="relative">
        <.icon
          name="hero-magnifying-glass"
          class="size-4 text-base-content/60 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none"
        />
        <input
          type="text"
          id="palette-search-input"
          name="palette_search"
          phx-hook="FocusInput"
          phx-keydown="palette_keydown"
          phx-change="palette_search"
          phx-debounce="100"
          value={@palette_search}
          placeholder={gettext("Search projects...")}
          class="input input-bordered w-full pl-9 text-sm"
        />
      </div>
    </div>

    <!-- Scrollable list -->
    <div
      id="palette-project-list"
      class="project-palette-list overflow-y-auto flex-1 p-2"
      phx-hook="PaletteList"
    >
      <%= if @filtered_projects != [] do %>
        <p class="text-2xs font-semibold uppercase tracking-wide text-base-content/60 px-2 py-1">
          {gettext("Projects")}
        </p>
        <%= for {project, i} <- Enum.with_index(@filtered_projects) do %>
          <div class="relative group">
            <button
              type="button"
              phx-click="select_project"
              phx-value-path={project.path}
              data-selected={@palette_selected_index == i}
              class="project-palette-item w-full flex items-center gap-3 px-3 py-2 min-h-[var(--row-h)] rounded-lg text-left transition-colors"
            >
              <.icon name="hero-folder" class="size-4 shrink-0" />
              <div class="min-w-0 flex-1">
                <div class="text-sm font-medium font-mono truncate">
                  {display_name(project)}
                </div>
                <div class="text-xs text-base-content/70 font-mono truncate" title={project.path}>
                  {project.path}
                </div>
              </div>
            </button>
            <%!-- Forget button: a sibling of the row button (not nested) so
                 clicking it never triggers the row's select_project action;
                 phx-stop-propagation is defense in depth. Barely visible by
                 default (opacity-0), appears on row hover, turns red on its
                 own hover. Available on LOCAL and REMOTE nodes alike.
                 zh_CN: Forget project → 从项目列表中移除该项目 --%>
            <button
              type="button"
              phx-click="forget_project"
              phx-value-point={Map.get(project, :point) || project.path}
              phx-stop-propagation
              aria-label={gettext("Forget %{name}", name: project.name)}
              title={gettext("Forget project")}
              class="absolute right-1.5 top-1/2 -translate-y-1/2 p-2 rounded-md opacity-0 group-hover:opacity-100 pointer-events-none group-hover:pointer-events-auto text-base-content/60 hover:text-error hover:bg-error/10 transition-opacity"
            >
              <.icon name="hero-trash" class="size-4" />
            </button>
          </div>
        <% end %>
      <% end %>

      <%= if @filtered_projects != [] do %>
        <div class="border-t border-base-200 my-1"></div>
      <% end %>

      <!-- Actions -->
      <button
        type="button"
        phx-click="palette_mode"
        phx-value-mode="open_path"
        data-workbench-project-window="open"
        data-selected={@palette_selected_index == @action_base}
        class="project-palette-item w-full flex items-center gap-3 px-3 py-2 min-h-[var(--row-h)] rounded-lg text-left transition-colors"
      >
        <.icon name="hero-folder-open" class="size-4 shrink-0" />
        <span class="text-sm">{gettext("Open Project by Path")}</span>
      </button>

      <%= unless @remote do %>
        <button
          type="button"
          phx-click="palette_mode"
          phx-value-mode="new_project"
          data-workbench-project-window="create"
          data-selected={@palette_selected_index == @action_base + 1}
          class="project-palette-item w-full flex items-center gap-3 px-3 py-2 min-h-[var(--row-h)] rounded-lg text-left transition-colors"
        >
          <.icon name="hero-plus-circle" class="size-4 shrink-0" />
          <span class="text-sm">{gettext("Create New Project")}</span>
        </button>
      <% end %>

      <%!-- New Workspace — available on LOCAL and REMOTE nodes alike: a
           workspace is pure VCT metadata (no OS path, no filesystem touch). --%>
      <button
        type="button"
        phx-click="palette_mode"
        phx-value-mode="new_workspace"
        data-selected={@palette_selected_index == @new_workspace_index}
        class="project-palette-item w-full flex items-center gap-3 px-3 py-2 min-h-[var(--row-h)] rounded-lg text-left transition-colors"
      >
        <.icon name="hero-rectangle-stack" class="size-4 shrink-0" />
        <span class="text-sm">{gettext("New Workspace")}</span>
      </button>

      <%= if @filtered_projects == [] and @palette_search != "" do %>
        <p class="text-xs text-base-content/60 px-3 py-2 text-center">
          {gettext("No matching projects")}
        </p>
      <% end %>

      <%!-- Workspaces — rendered after the project rows AND the action buttons
           so the existing keyboard index math above is untouched. Each row has
           its own OPEN action (a workspace point is an executable READ-ONLY
           VIRTUAL NODE) next to its member toggle, but neither button is an
           indexed palette item: the keyboard list still covers projects and
           the three actions only. --%>
      <%= if @workspace_view != [] do %>
        <div class="border-t border-base-200 my-1"></div>
        <p class="text-2xs font-semibold uppercase tracking-wide text-base-content/60 px-2 py-1">
          {gettext("Workspaces")}
        </p>
        <p class="text-xs text-base-content/60 px-2 pb-1">
          <%!-- zh_CN: 工作区作为只读虚拟节点，可读全部成员项目，仅能修改本节点的 CONTEXT.md --%>
          {gettext(
            "A workspace runs as a read-only node: agents can read every member project, but only its CONTEXT.md context can change here."
          )}
        </p>
        <%= for ws <- @workspace_view do %>
          <div
            id={"workspace-row-#{ws.slug}"}
            data-workspace-point={ws.point}
            class="px-2 py-1"
          >
            <div class="flex items-start gap-2">
              <div class="min-w-0 flex-1">
                <div class="text-sm font-medium truncate">{ws.name}</div>
                <%= if is_binary(ws.point) do %>
                  <div class="text-xs text-base-content/70 font-mono truncate" title={ws.point}>
                    {ws.point}
                  </div>
                <% end %>
                <%= if is_binary(ws.description) do %>
                  <div class="text-xs text-base-content/60 truncate">
                    {ws.description}
                  </div>
                <% end %>
              </div>
              <div class="flex items-center gap-1 shrink-0">
                <%!-- Toggle only: this button expands/collapses the member
                     list and never opens or activates anything (the Open
                     action below is the row's own navigation). --%>
                <button
                  type="button"
                  phx-click="toggle_workspace"
                  phx-value-point={ws.point}
                  aria-expanded={to_string(ws.expanded?)}
                  class="btn btn-ghost btn-sm gap-1 shrink-0"
                >
                  <span class="text-xs font-normal">
                    {gettext("%{count} members", count: ws.count)}
                  </span>
                  <.icon
                    name={if ws.expanded?, do: "hero-chevron-up", else: "hero-chevron-down"}
                    class="size-3"
                  />
                </button>
                <%!-- Open the workspace POINT as a read-only virtual node. A row
                     without a point renders no action at all. zh_CN: Open
                     workspace → 打开工作区 --%>
                <%= if is_binary(ws.point) do %>
                  <button
                    type="button"
                    phx-click="open_workspace"
                    phx-value-point={ws.point}
                    class="btn btn-ghost btn-sm shrink-0"
                  >
                    <span class="text-xs font-normal">{gettext("Open workspace")}</span>
                  </button>
                <% end %>
              </div>
            </div>

            <%= if ws.expanded? do %>
              <%= if ws.empty? do %>
                <p class="text-xs text-base-content/60 pl-2 mt-1">
                  {gettext("No members yet.")}
                </p>
              <% else %>
                <ul class="mt-1.5 space-y-1 border-l border-base-200 pl-2">
                  <%= for member <- ws.resolved do %>
                    <li
                      data-workspace-member={member.ref_key}
                      title={member.ref_key}
                      class="flex items-center gap-2 min-w-0"
                    >
                      <.icon name="hero-folder" class="size-3 shrink-0" />
                      <span class="min-w-0 flex-1">
                        <span class="block text-xs font-medium truncate">
                          {member.name}
                        </span>
                        <%= if is_binary(member.ref_key) do %>
                          <span class="block text-xs text-base-content/60 font-mono truncate">
                            {member.ref_key}
                          </span>
                        <% end %>
                      </span>
                    </li>
                  <% end %>
                  <%= for ref_key <- ws.missing do %>
                    <li
                      data-workspace-missing={ref_key}
                      title={ref_key}
                      class="flex items-center gap-2 min-w-0"
                    >
                      <.icon name="hero-question-mark-circle" class="size-3 shrink-0 text-warning" />
                      <span class="min-w-0 flex-1 text-xs text-base-content/70 font-mono truncate">
                        {ref_key}
                      </span>
                      <span class="badge badge-warning badge-xs shrink-0">{gettext("Missing")}</span>
                    </li>
                  <% end %>
                  <%= for ref_key <- ws.nested do %>
                    <li
                      data-workspace-nested={ref_key}
                      title={ref_key}
                      class="flex items-center gap-2 min-w-0"
                    >
                      <.icon name="hero-rectangle-stack" class="size-3 shrink-0" />
                      <span class="min-w-0 flex-1 text-xs text-base-content/70 font-mono truncate">
                        {ref_key}
                      </span>
                      <span class="badge badge-ghost badge-xs shrink-0">{gettext("Workspace")}</span>
                    </li>
                  <% end %>
                </ul>
              <% end %>
            <% end %>
          </div>
        <% end %>
      <% end %>
    </div>

    <!-- Footer keyboard hints -->
    <div class="project-palette-footer px-3 py-2 border-t border-base-200 flex items-center gap-3 text-xs text-base-content/60">
      <span><kbd>↑↓</kbd> {gettext("Navigate")}</span>
      <span><kbd>↵</kbd> {gettext("Select")}</span>
      <span><kbd>Esc</kbd> {gettext("Close")}</span>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # palette_open_path/1 — Path input with autocomplete (Open by Path mode)
  # ---------------------------------------------------------------------------

  attr(:path_suggestions, :list, default: [])
  attr(:tauri_detected, :boolean, default: false)
  attr(:remote, :boolean, default: false)

  defp palette_open_path(assigns) do
    ~H"""
    <!-- Header with back button -->
    <div class="flex items-center gap-2 p-3 border-b border-base-200">
      <button
        type="button"
        phx-click="palette_mode"
        phx-value-mode="menu"
        class="btn btn-ghost btn-sm btn-circle shrink-0"
      >
        <.icon name="hero-arrow-left" class="size-4" />
      </button>
      <span class="text-sm font-semibold">{gettext("Open Project by Path")}</span>
    </div>

    <!-- Path form -->
    <div class="p-3">
      <.form for={%{}} phx-submit="open_project" class="flex flex-col gap-2">
        <div class="flex items-center gap-2">
          <%= if @tauri_detected and !@remote do %>
            <button
              type="button"
              id="project-path-browse-button"
              class="btn btn-sm btn-ghost gap-1 shrink-0 transition hover:ring-2 hover:ring-(--project-ring-accent)/50"
              phx-hook="DirectoryPicker"
              data-picker-id="project"
            >
              <.icon name="hero-folder-open" class="size-4" /> {gettext("Browse")}
            </button>
          <% end %>
          <div class="picker-container flex-1">
            <input
              type="text"
              name="path"
              class="input input-bordered w-full pr-8 font-mono text-sm"
              placeholder={gettext("Project path")}
              autofocus
              phx-hook="PathAutocomplete"
              phx-change="path_input"
              phx-debounce="150"
              phx-keydown="palette_keydown"
              phx-key="Escape"
              id="project-path-input"
              list="path-suggestions"
            />
            <datalist id="path-suggestions">
              <%= for suggestion <- @path_suggestions do %>
                <option value={suggestion}></option>
              <% end %>
            </datalist>
          </div>
        </div>

        <button type="submit" class="btn btn-primary btn-sm gap-1 self-end">
          <.icon name="hero-check" class="size-4" /> {gettext("Open")}
        </button>
      </.form>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # palette_new_project/1 — New project creation form (Create New mode)
  # ---------------------------------------------------------------------------

  attr(:path_suggestions, :list, default: [])
  attr(:tauri_detected, :boolean, default: false)
  attr(:remote, :boolean, default: false)

  defp palette_new_project(assigns) do
    ~H"""
    <!-- Header with back button -->
    <div class="flex items-center gap-2 p-3 border-b border-base-200">
      <button
        type="button"
        phx-click="palette_mode"
        phx-value-mode="menu"
        class="btn btn-ghost btn-sm btn-circle shrink-0"
      >
        <.icon name="hero-arrow-left" class="size-4" />
      </button>
      <span class="text-sm font-semibold">{gettext("Create New Project")}</span>
    </div>

    <!-- New project form -->
    <div class="p-3">
      <.form for={%{}} phx-submit="create_project" class="flex flex-col gap-2">
        <!-- Project path -->
        <div>
          <label class="label py-1">
            <span class="label-text text-sm font-medium">{gettext("Project path")}</span>
          </label>
          <div class="flex items-center gap-2">
            <%= if @tauri_detected and !@remote do %>
              <button
                type="button"
                id="new-project-location-browse-button"
                class="btn btn-sm btn-ghost gap-1 shrink-0 transition hover:ring-2 hover:ring-(--project-ring-accent)/50"
                phx-hook="DirectoryPicker"
                data-picker-id="new-project"
              >
                <.icon name="hero-folder-open" class="size-4" /> {gettext("Browse")}
              </button>
            <% end %>
            <div class="picker-container flex-1">
              <input
                type="text"
                name="path"
                class="input input-bordered w-full font-mono text-sm"
                placeholder={gettext("Project path")}
                id="new-project-path-input"
                phx-hook="PathAutocomplete"
                phx-change="new_project_path_input"
                phx-debounce="150"
                list="new-project-path-suggestions"
              />
              <datalist id="new-project-path-suggestions">
                <%= for suggestion <- @path_suggestions do %>
                  <option value={suggestion}></option>
                <% end %>
              </datalist>
            </div>
          </div>
        </div>

        <div class="flex gap-2">
          <button type="submit" class="btn btn-primary btn-sm flex-1 gap-1">
            <.icon name="hero-check" class="size-4" /> {gettext("Create")}
          </button>
        </div>
      </.form>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # palette_new_workspace/1 — New workspace form (group existing projects)
  #
  # A workspace is a pure VCT GROUPING point: it carries a name, an optional
  # description and an ORDERED member list, and it is never a runnable project.
  # The member order is the click order — the server owns it in
  # `new_workspace_members` (so the chips above the picker show position
  # numbers) and submits it verbatim.
  # ---------------------------------------------------------------------------

  attr(:projects, :list, default: [])
  attr(:new_workspace_members, :list, default: [])

  defp palette_new_workspace(assigns) do
    ~H"""
    <!-- Header with back button -->
    <div class="flex items-center gap-2 p-3 border-b border-base-200">
      <button
        type="button"
        phx-click="palette_mode"
        phx-value-mode="menu"
        class="btn btn-ghost btn-sm btn-circle shrink-0"
      >
        <.icon name="hero-arrow-left" class="size-4" />
      </button>
      <span class="text-sm font-semibold">{gettext("New Workspace")}</span>
    </div>

    <div class="p-3">
      <.form
        for={%{}}
        id="new-workspace-form"
        phx-submit="create_workspace"
        class="flex flex-col gap-2"
      >
        <div>
          <label class="label py-1">
            <span class="label-text text-sm font-medium">{gettext("Name")}</span>
          </label>
          <input
            type="text"
            id="new-workspace-name-input"
            name="name"
            required
            placeholder={gettext("Workspace name")}
            class="input input-bordered w-full"
          />
        </div>

        <div>
          <label class="label py-1">
            <span class="label-text text-sm font-medium">{gettext("Description (optional)")}</span>
          </label>
          <input
            type="text"
            id="new-workspace-description-input"
            name="description"
            placeholder={gettext("Short description of what this group is for")}
            class="input input-bordered w-full"
          />
        </div>

        <%!-- Selected members, in click order (the order is submitted verbatim). --%>
        <%= if @new_workspace_members != [] do %>
          <div class="flex flex-wrap gap-1">
            <%= for {point, index} <- Enum.with_index(@new_workspace_members) do %>
              <span
                data-workspace-selected={point}
                class="badge badge-primary badge-sm gap-1 max-w-full"
                title={point}
              >
                <span class="font-mono text-xs shrink-0">{index + 1}.</span>
                <span class="font-mono text-xs truncate">{point}</span>
              </span>
            <% end %>
          </div>
        <% end %>

        <%!-- Member picker — one clickable row per project link on this node. --%>
        <div class="max-h-48 overflow-y-auto rounded-lg border border-base-200">
          <%= if @projects == [] do %>
            <p class="text-xs text-base-content/60 px-2 py-3 text-center">
              {gettext("No projects to add yet. Open a project first.")}
            </p>
          <% else %>
            <%= for project <- @projects do %>
              <% project_point = Map.get(project, :point) %>
              <% selected? = is_binary(project_point) and project_point in @new_workspace_members %>
              <button
                type="button"
                data-workspace-pick={project_point}
                data-selected={selected?}
                phx-click="toggle_workspace_member"
                phx-value-point={project_point}
                phx-value-path={Map.get(project, :path)}
                class="w-full flex items-center gap-2 px-2 py-1.5 min-h-[var(--row-h)] text-left transition-colors hover:bg-base-200/60"
              >
                <.icon
                  name={if selected?, do: "hero-check-circle", else: "hero-plus-circle"}
                  class={
                    if selected?,
                      do: "size-3.5 shrink-0 text-primary-standalone",
                      else: "size-3.5 shrink-0"
                  }
                />
                <span class="min-w-0 flex-1">
                  <span class="block text-xs font-medium truncate">{display_name(project)}</span>
                  <span class="block text-xs text-base-content/60 font-mono truncate">
                    {project_point || Map.get(project, :path)}
                  </span>
                </span>
              </button>
            <% end %>
          <% end %>
        </div>

        <button type="submit" class="btn btn-primary btn-sm gap-1">
          <.icon name="hero-check" class="size-4" /> {gettext("Create or update")}
        </button>
        <p class="text-xs text-base-content/60">
          <%!-- zh_CN: 同名工作区会被整体替换（名称、成员与描述一起覆盖），不会新增第二个 --%>
          {gettext("An existing workspace with the same name is replaced, not duplicated.")}
        </p>
      </.form>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Workspace view helpers — TOTAL over any shape.
  #
  # A workspace entry reaching the palette is the view map built by
  # `EvoDashWeb.ProjectsLive.AsyncLoad.load_workspaces/3`
  # (`%{workspace: link, resolved: [link], missing: [ref], nested: [ref]}`),
  # but a bare `%EvoGit.VCT.Link{}` (or a partially-built map) renders too.
  # Every field is treated as possibly nil.
  # ---------------------------------------------------------------------------

  # The ONE builder the palette renders from: every per-workspace value is
  # computed exactly ONCE per render here, so the template only reads fields
  # and never re-traverses the member lists per call.
  defp workspace_rows(workspaces, expanded_workspaces) do
    expanded = list_or_empty(expanded_workspaces)

    workspaces
    |> list_or_empty()
    |> Enum.map(fn entry ->
      point = workspace_point(entry)
      resolved = workspace_resolved(entry)
      missing = workspace_missing(entry)
      nested = workspace_nested(entry)
      count = length(resolved) + length(missing) + length(nested)

      %{
        point: point,
        slug: workspace_slug(point),
        name: workspace_name(entry),
        description: workspace_description(entry),
        count: count,
        expanded?: is_binary(point) and point in expanded,
        resolved: Enum.map(resolved, &workspace_member_row/1),
        missing: Enum.map(missing, &ref_string/1),
        nested: Enum.map(nested, &ref_string/1),
        empty?: count == 0
      }
    end)
  end

  defp workspace_member_row(member) when is_map(member) do
    %{ref_key: member_ref_key(member), name: display_name(member)}
  end

  defp workspace_member_row(_member), do: %{ref_key: nil, name: nil}

  defp workspace_link(%{workspace: %{} = link}), do: link
  defp workspace_link(%{} = entry), do: entry
  defp workspace_link(_entry), do: %{}

  defp workspace_point(entry) do
    case Map.get(workspace_link(entry), :point) do
      point when is_binary(point) -> point
      _ -> nil
    end
  end

  # Primary line: display name → point → point slug.
  defp workspace_name(entry) do
    link = workspace_link(entry)
    name = Map.get(link, :name)

    cond do
      is_binary(name) and String.trim(name) != "" -> name
      is_binary(workspace_point(entry)) -> workspace_point(entry)
      true -> workspace_slug(workspace_point(entry))
    end
  end

  defp workspace_description(entry) do
    case Map.get(workspace_link(entry), :description) do
      description when is_binary(description) ->
        if String.trim(description) == "", do: nil, else: description

      _ ->
        nil
    end
  end

  defp workspace_resolved(entry), do: Map.get(entry, :resolved) |> list_or_empty()
  defp workspace_missing(entry), do: Map.get(entry, :missing) |> list_or_empty()
  defp workspace_nested(entry), do: Map.get(entry, :nested) |> list_or_empty()

  defp list_or_empty(list) when is_list(list), do: list
  defp list_or_empty(_other), do: []

  # A resolved member's DOM/ref key: its point, else its OS path.
  defp member_ref_key(member) do
    point = Map.get(member, :point)
    path = Map.get(member, :path)

    cond do
      is_binary(point) and point != "" -> point
      is_binary(path) and path != "" -> path
      true -> nil
    end
  end

  # A stored member ref (`%{"point" => … | nil, "path" => … | nil}`, atom keys
  # tolerated) as ONE displayable string: the non-nil point, else the path.
  defp ref_string(ref) when is_binary(ref), do: ref

  defp ref_string(ref) when is_map(ref) do
    point = Map.get(ref, "point") || Map.get(ref, :point)
    path = Map.get(ref, "path") || Map.get(ref, :path)

    cond do
      is_binary(point) and point != "" -> point
      is_binary(path) and path != "" -> path
      true -> ""
    end
  end

  defp ref_string(ref) when is_list(ref),
    do: ref |> List.wrap() |> Enum.map(&ref_string/1) |> Enum.join(" ")

  defp ref_string(_ref), do: ""

  # A stable, DOM-safe id fragment for a workspace point
  # (`vct:///workspaces/my-group` → `my-group`).
  defp workspace_slug(point) when is_binary(point) do
    slug =
      point
      |> String.replace_prefix("vct:///workspaces/", "")
      |> String.replace(~r/[^A-Za-z0-9_-]+/, "-")
      |> String.trim("-")

    if slug == "", do: "unknown", else: slug
  end

  defp workspace_slug(_point), do: "unknown"

  # ---------------------------------------------------------------------------
  # project_settings_panel/1 — Collapsible settings accordion
  #
  # Uses a native <details> element with open={@show} for the toggle.
  # Styled identically to the Advanced Options accordion in
  # TaskFormComponents for visual consistency. Works at any width within
  # the centered hero column layout.
  # ---------------------------------------------------------------------------

  attr(:active_project, :string, required: true)
  attr(:show, :boolean, default: false)
  attr(:project_config, :map, default: nil)
  attr(:worktree_script, :string, default: nil)
  attr(:commands, :map, default: %{})
  attr(:foreign_repos, :list, default: [])
  attr(:foreign_repo_path_suggestions, :list, default: [])
  attr(:show_add_foreign_repo, :boolean, default: false)
  attr(:new_repo_id, :string, default: "")
  attr(:new_repo_path, :string, default: "")
  attr(:new_repo_description, :string, default: "")
  attr(:tauri_detected, :boolean, default: false)
  attr(:platform, :string, default: "linux")
  attr(:remote, :boolean, default: false)
  attr(:new_repo_base_sha, :string, default: "")
  attr(:editing_foreign_repo_id, :string, default: nil)
  attr(:foreign_repo_edit_form, :map, default: nil)

  def project_settings_panel(assigns) do
    ~H"""
    <%= if @show do %>
      <div class="rounded-xl bg-base-100 border border-base-200 shadow-sm overflow-hidden">
        <div
          class="p-3.5 cursor-pointer hover:bg-base-200/30 transition-colors flex items-center gap-2"
          phx-click="toggle_project_settings"
          phx-value-project={@active_project}
        >
          <%!-- Same disclosure chevron as Task Options' Advanced options; the
               panel only renders while open, so it keeps the open rotation. --%>
          <.icon name="hero-chevron-right" class="size-4 shrink-0 rotate-90" />
          <span class="text-base font-semibold flex-1">{gettext("Project Settings")}</span>
          <!-- Config status indicator -->
          <%= if @project_config do %>
            <span class="badge badge-success badge-xs gap-0.5">
              <.icon name="hero-check-circle" class="size-3" /> {gettext("genesis.toml")}
            </span>
          <% else %>
            <span class="badge badge-ghost badge-xs gap-0.5">
              <.icon name="hero-document-text" class="size-3" /> {gettext("Defaults")}
            </span>
          <% end %>
        </div>

        <div class="p-4 pt-2 space-y-4 border-t border-base-200">
          <.project_settings_body {assigns} />
        </div>
      </div>
    <% end %>
    """
  end

  # ---------------------------------------------------------------------------
  # project_settings_tab/1 — "Project Settings" tab content for the config
  # dropdown. Renders the same body as project_settings_panel/1 but WITHOUT the
  # collapsible accordion header (the dropdown tab provides the framing).
  # ---------------------------------------------------------------------------

  attr(:active_project, :string, required: true)
  attr(:project_config, :map, default: nil)
  attr(:worktree_script, :string, default: nil)
  attr(:commands, :map, default: %{})
  attr(:foreign_repos, :list, default: [])
  attr(:foreign_repo_path_suggestions, :list, default: [])
  attr(:show_add_foreign_repo, :boolean, default: false)
  attr(:new_repo_id, :string, default: "")
  attr(:new_repo_path, :string, default: "")
  attr(:new_repo_description, :string, default: "")
  attr(:tauri_detected, :boolean, default: false)
  attr(:platform, :string, default: "linux")
  attr(:remote, :boolean, default: false)
  attr(:new_repo_base_sha, :string, default: "")
  attr(:editing_foreign_repo_id, :string, default: nil)
  attr(:foreign_repo_edit_form, :map, default: nil)
  attr(:virtual_node?, :boolean, default: false)
  attr(:point, :string, default: nil)
  attr(:physical_path, :string, default: nil)

  def project_settings_tab(assigns) do
    ~H"""
    <.project_link_identity point={@point} physical_path={@physical_path} />
    <%= if @virtual_node? do %>
      <.project_settings_virtual_node_note />
    <% else %>
      <div class="space-y-4">
        <.project_settings_body {assigns} />
      </div>
    <% end %>
    """
  end

  @doc """
  Compact, read-only VCT identity for the active selection: its link point
  (`vct:///…`, from the VCT registry — never computed here) and its physical
  path (`<data_dir>/vct/<segments>`, resolved by the CORE through
  `EvoDash.NodeContext.physical_path/2`).

  Degrades to rendering NOTHING: no point means no row at all (an unlinked
  project or an older remote node), and a failed/unavailable physical-path read
  renders no physical-path row — never a placeholder or a stray label.
  """
  attr(:point, :string, default: nil)
  attr(:physical_path, :string, default: nil)

  def project_link_identity(assigns) do
    ~H"""
    <div
      :if={is_binary(@point) and @point != ""}
      id="project-link-identity"
      class="space-y-1.5"
    >
      <div class="bg-base-200/40 rounded-lg p-2.5 border border-base-200">
        <%!-- zh_CN: 链接点 = 该项目的 VCT 链接地址（vct:///…），规范的规范化位置名 --%>
        <p class="text-2xs text-base-content/70 font-medium uppercase tracking-wide">
          {gettext("Link point")}
        </p>
        <p data-project-link-point class="text-xs font-mono mt-0.5 truncate" title={@point}>
          {@point}
        </p>
      </div>
      <div
        :if={is_binary(@physical_path) and @physical_path != ""}
        class="bg-base-200/40 rounded-lg p-2.5 border border-base-200"
      >
        <%!-- zh_CN: 物理路径 = 链接点在磁盘上的实际位置（由核心解析，前端不拼接） --%>
        <p class="text-2xs text-base-content/70 font-medium uppercase tracking-wide">
          {gettext("Physical path")}
        </p>
        <p
          data-project-physical-path
          class="text-xs font-mono mt-0.5 truncate"
          title={@physical_path}
        >
          {@physical_path}
        </p>
      </div>
    </div>
    """
  end

  # The one honest degrade for a virtual (`vct:///workspaces/<slug>`) node: it
  # owns no repository, so no genesis.toml fields, foreign-repo editor or
  # git/branch card apply — it only hosts context (CONTEXT.md).
  attr(:class, :string, default: nil)

  def project_settings_virtual_node_note(assigns) do
    ~H"""
    <div
      id="project-settings-virtual-node"
      role="status"
      class={["text-sm text-base-content/70", @class]}
    >
      <%!-- zh_CN: 虚拟节点（vct:///workspaces/…）只承载上下文（CONTEXT.md），没有仓库。 --%>
      {gettext(
        "Project settings, foreign repositories and the branch/git card are not available for a virtual node: a vct:/// node owns no repository, it only hosts context (CONTEXT.md)."
      )}
    </div>
    """
  end

  # Shared body content for both the legacy panel and the dropdown tab.
  attr(:remote, :boolean, default: false)

  defp project_settings_body(assigns) do
    # Sorted ONCE per render: the template reads the list, never re-sorts it.
    # TOTAL — a nil/non-enumerable `commands` value degrades to no rows.
    commands = sorted_commands(assigns.commands)
    assigns = assign(assigns, :sorted_commands, commands)

    ~H"""
    <!-- Config status -->
    <p class="text-sm">
      <%= if @project_config do %>
        <span class="text-success flex items-center gap-1">
          <.icon name="hero-check-circle" class="size-4" /> {gettext(
            "genesis.toml found — using project settings"
          )}
        </span>
      <% else %>
        <span class="text-base-content/70 flex items-center gap-1">
          <.icon name="hero-information-circle" class="size-4" /> {gettext(
            "No genesis.toml — using global defaults"
          )}
        </span>
      <% end %>
    </p>

    <!-- Project Root -->
    <div class="bg-base-200/40 rounded-lg p-2.5 border border-base-200">
      <p class="text-2xs text-base-content/70 font-medium uppercase tracking-wide">
        {gettext("Project Root")}
      </p>
      <p class="text-xs font-mono mt-0.5 truncate">{@active_project}</p>
    </div>

    <%= if @worktree_script do %>
      <div class="bg-base-200/40 rounded-lg p-2.5 border border-base-200">
        <p class="text-2xs text-base-content/70 font-medium uppercase tracking-wide">
          {gettext("Worktree Init Script")}
        </p>
        <p class="text-xs font-mono mt-0.5">{@worktree_script}</p>
      </div>
    <% end %>

    <!-- Dev Commands -->
    <%= if @sorted_commands != [] do %>
      <div class="border-t border-base-200 pt-3">
        <h3 class="text-base font-semibold flex items-center gap-2 mb-2">
          <.icon name="hero-terminal" class="size-4 text-secondary" /> {gettext("Dev Commands")}
          <.tip text={
            gettext("Quick shortcuts for common development commands. Click Run to execute.")
          } />
        </h3>
        <div class="space-y-1.5">
          <%= for {name, cmd} <- @sorted_commands do %>
            <div class="flex items-center gap-2 bg-base-200/40 rounded-lg p-2 border border-base-200 border-l-2 border-l-accent/40">
              <span class="badge badge-accent badge-sm font-mono">{name}</span>
              <span class="text-xs font-mono flex-1 truncate">{cmd}</span>
              <button class="btn btn-ghost btn-sm" phx-click="run_command" phx-value-command={name}>
                <.icon name="hero-play" class="size-3" /> {gettext("Run")}
              </button>
            </div>
          <% end %>
        </div>
      </div>
    <% end %>

    <!-- Foreign Repos -->
    <div class="border-t border-base-200 pt-3">
      <h3 class="text-sm font-medium flex items-center gap-2 mb-1">
        <.icon name="hero-server-stack" class="size-4 text-secondary" /> {gettext(
          "Foreign Repositories"
        )}
      </h3>
      <%!-- zh_CN: 旧机制（legacy）：外来仓库仍受支持，但已被 VCT 链接和工作区成员取代。 --%>
      <p class="text-xs text-base-content/70 mb-2">
        {gettext(
          "Legacy: foreign repos are additional codebases accessible to agents during task execution, useful for referencing original code or related projects. Superseded by VCT links and workspace members, but still supported."
        )}
      </p>

      <%= if @foreign_repos == [] do %>
        <div class="border-2 border-dashed border-base-300 rounded-lg p-4 text-center text-base-content/60">
          <.icon name="hero-server-stack" class="size-6 mx-auto mb-1 opacity-30" />
          <p class="text-xs font-medium">{gettext("No foreign repositories registered")}</p>
        </div>
      <% else %>
        <div class="space-y-2">
          <%= for repo <- @foreign_repos do %>
            <% accent_class =
              if ForeignRepo.primary?(repo.id), do: "bg-primary", else: "bg-secondary/60" %>
            <% badge_class =
              if ForeignRepo.primary?(repo.id), do: "badge-primary", else: "badge-ghost" %>
            <% edit_form = Map.get(assigns, :foreign_repo_edit_form) || %{} %>
            <div class="bg-base-100 rounded-lg p-2.5 border border-base-200 relative group flex flex-col gap-1 hover:border-secondary/30 transition-colors">
              <div class={"absolute left-0 top-0 bottom-0 w-1 rounded-l-lg #{accent_class}"}></div>
              <div class="flex items-center justify-between ml-2 gap-2">
                <span class="flex items-center gap-1.5 min-w-0">
                  <span class={"badge #{badge_class} badge-sm font-mono shrink-0"}>
                    {repo.id}
                  </span>
                  <%= if repo.writable do %>
                    <span class="badge badge-warning badge-sm shrink-0"><%!-- zh_CN: Writable → 可写：可写的外来仓库会获得独立工作树和 evogit-agent-* 分支，参与任务但不会被任务合并 --%>{gettext(
                      "Writable"
                    )}</span>
                  <% end %>
                  <%= if repo.base_sha do %>
                    <code
                      class="text-xs font-mono text-base-content/70 truncate"
                      title={repo.base_sha}
                    >
                      {repo.base_sha}
                    </code>
                  <% end %>
                </span>
                <%= unless ForeignRepo.primary?(repo.id) do %>
                  <span class="flex items-center gap-0.5 opacity-0 group-hover:opacity-100 transition-opacity shrink-0">
                    <button
                      class="btn btn-ghost btn-sm btn-square"
                      phx-click="edit_foreign_repo"
                      phx-value-repo_id={repo.id}
                    >
                      <.icon name="hero-pencil" class="size-3" />
                    </button>
                    <button
                      class="btn btn-ghost btn-sm btn-square text-error"
                      phx-click="remove_foreign_repo"
                      phx-value-repo_id={repo.id}
                    >
                      <.icon name="hero-trash" class="size-3" />
                    </button>
                  </span>
                <% end %>
              </div>
              <%= if Map.get(assigns, :editing_foreign_repo_id) == repo.id do %>
                <div class="ml-2 mt-1 border-t border-base-200 pt-2">
                  <.form for={%{}} phx-submit="save_foreign_repo" class="space-y-2">
                    <div>
                      <label class="label py-1">
                        <span class="label-text text-sm font-medium">{gettext("Repo ID")}</span>
                      </label>
                      <input
                        type="text"
                        name="repo_id"
                        value={Map.get(edit_form, :repo_id, repo.id)}
                        readonly
                        class="input input-bordered w-full font-mono opacity-60"
                      />
                    </div>
                    <div>
                      <label class="label py-1">
                        <span class="label-text text-sm font-medium">{gettext("Path")}</span>
                      </label>
                      <input
                        type="text"
                        name="path"
                        value={Map.get(edit_form, :path, repo.root)}
                        class="input input-bordered w-full font-mono"
                      />
                    </div>
                    <div>
                      <label class="label py-1">
                        <span class="label-text text-sm font-medium">{gettext(
                          "Description (optional)"
                        )}</span>
                      </label>
                      <input
                        type="text"
                        name="description"
                        value={Map.get(edit_form, :description, repo.description)}
                        placeholder={gettext("Short description of what this repo does")}
                        class="input input-bordered w-full"
                      />
                    </div>
                    <label class="flex items-center gap-2 cursor-pointer">
                      <input
                        type="checkbox"
                        name="writable"
                        value="true"
                        class="checkbox checkbox-sm checkbox-warning"
                        checked={Map.get(edit_form, :writable, repo.writable) in [true, "true"]}
                      />
                      <span class="label-text text-sm font-medium"><%!-- zh_CN: Writable → 可写：可写的外来仓库会获得独立工作树和 evogit-agent-* 分支，参与任务但不会被任务合并 --%>{gettext(
                        "Writable"
                      )}</span>
                    </label>
                    <div>
                      <label class="label py-1">
                        <span class="label-text text-sm font-medium">{gettext("Starting Commit")}</span>
                      </label>
                      <input
                        type="text"
                        name="base_sha"
                        value={Map.get(edit_form, :base_sha, repo.base_sha)}
                        placeholder={gettext("branch or SHA, blank = HEAD")}
                        class="input input-bordered w-full font-mono"
                      />
                    </div>
                    <div class="flex gap-2">
                      <button type="submit" class="btn btn-primary btn-sm flex-1 gap-1">
                        <.icon name="hero-check" class="size-3" /> {gettext("Save")}
                      </button>
                      <button
                        type="button"
                        class="btn btn-ghost btn-sm"
                        phx-click="cancel_edit_foreign_repo"
                      >
                        {gettext("Cancel")}
                      </button>
                    </div>
                  </.form>
                </div>
              <% else %>
                <div class="ml-2 mt-1">
                  <span class="text-xs font-mono block truncate" title={repo.root}>{repo.root}</span>
                  <%= if repo.description do %>
                    <span class="text-xs text-base-content/70 block mt-0.5">{repo.description}</span>
                  <% end %>
                </div>
              <% end %>
            </div>
          <% end %>
        </div>
      <% end %>

      <!-- Add Foreign Repo -->
      <%= if @show_add_foreign_repo do %>
        <div class="mt-2 border border-base-200 rounded-lg p-3 bg-base-200/20 animate-slide-down">
          <.form for={%{}} phx-submit="add_foreign_repo" class="space-y-2">
            <div>
              <label class="label py-1">
                <span class="label-text text-sm font-medium">{gettext("Repo ID")}
                <.tip text={
                  gettext("A unique identifier for this repository (e.g., 'original', 'upstream')")
                } /></span>
              </label>
              <input
                type="text"
                name="repo_id"
                value={@new_repo_id}
                placeholder="e.g., original"
                class="input input-bordered w-full font-mono"
                required
              />
            </div>
            <div>
              <label class="label py-1">
                <span class="label-text text-sm font-medium">{gettext("Path")}
                <.tip text={gettext("Absolute path to the repository root on this machine")} /></span>
              </label>
              <div class="flex items-center gap-2">
                <div class="picker-container relative flex-1">
                  <input
                    type="text"
                    name="path"
                    value={@new_repo_path}
                    placeholder={platform_placeholder(@platform)}
                    class="input input-bordered w-full font-mono pr-8"
                    required
                    id="foreign-repo-path-input"
                    phx-hook="PathAutocomplete"
                    phx-change="foreign_repo_path_input"
                    phx-debounce="150"
                    list="foreign-repo-path-suggestions"
                  />
                  <datalist id="foreign-repo-path-suggestions">
                    <%= for suggestion <- @foreign_repo_path_suggestions do %>
                      <option value={suggestion}></option>
                    <% end %>
                  </datalist>
                </div>
                <%= if @tauri_detected and !@remote do %>
                  <button
                    type="button"
                    id="foreign-repo-path-browse-button"
                    class="btn btn-sm btn-ghost gap-1 shrink-0 transition hover:ring-2 hover:ring-(--project-ring-accent)/50"
                    phx-hook="DirectoryPicker"
                    data-picker-id="foreign-repo"
                  >
                    <.icon name="hero-folder-open" class="size-4" /> {gettext("Browse")}
                  </button>
                <% end %>
              </div>
            </div>
            <div>
              <label class="label py-1">
                <span class="label-text text-sm font-medium">{gettext("Description (optional)")}</span>
              </label>
              <input
                type="text"
                name="description"
                value={@new_repo_description}
                placeholder={gettext("Short description of what this repo does")}
                class="input input-bordered w-full"
              />
            </div>
            <label class="flex items-center gap-2 cursor-pointer">
              <input
                type="checkbox"
                name="writable"
                value="true"
                class="checkbox checkbox-sm checkbox-warning"
              />
              <span class="label-text text-sm font-medium"><%!-- zh_CN: Writable → 可写：可写的外来仓库会获得独立工作树和 evogit-agent-* 分支，参与任务但不会被任务合并 --%>{gettext(
                "Writable"
              )}
              <.tip text={
                gettext(
                  "Writable foreign repos get their own worktree and evogit-agent-* branch, are tracked in the task report, but are never merged by the task."
                )
              } /></span>
            </label>
            <div>
              <label class="label py-1">
                <span class="label-text text-sm font-medium">{gettext("Starting Commit")}
                <%!-- zh_CN: 起始提交：分支名或提交哈希，留空表示 HEAD --%>
                <.tip text={gettext("Branch name or commit SHA, blank = HEAD")} /></span>
              </label>
              <input
                type="text"
                name="base_sha"
                value={Map.get(assigns, :new_repo_base_sha, "")}
                placeholder={gettext("branch or SHA, blank = HEAD")}
                class="input input-bordered w-full font-mono"
              />
            </div>
            <div class="flex gap-2">
              <button type="submit" class="btn btn-primary btn-sm flex-1 gap-1">
                <.icon name="hero-plus" class="size-3" /> {gettext("Add")}
              </button>
              <button
                type="button"
                class="btn btn-ghost btn-sm"
                phx-click="toggle_add_foreign_repo_form"
              >
                {gettext("Cancel")}
              </button>
            </div>
          </.form>
        </div>
      <% else %>
        <button
          class="btn btn-sm btn-outline btn-secondary w-full gap-1 mt-2"
          phx-click="toggle_add_foreign_repo_form"
        >
          <.icon name="hero-plus-circle" class="size-4" /> {gettext("Add Foreign Repo")}
        </button>
      <% end %>
    </div>
    """
  end

  # Dev-command pairs in a stable (sorted) order — TOTAL over any input shape.
  defp sorted_commands(commands) when is_map(commands), do: Enum.sort(commands)
  defp sorted_commands(commands) when is_list(commands), do: Enum.sort(commands)
  defp sorted_commands(_commands), do: []

  defp platform_placeholder(_platform), do: gettext("Project path")
end
