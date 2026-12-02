defmodule EvoDashWeb.ProjectComponents.Palette do
  @moduledoc """
  The command palette's menu body, path form and create form.

  ONE list, ONE row per workspace — and a workspace groups one or more projects
  (`docs/workspace-model.md` §1), so `menu/1` renders the FLAT workspace entry
  maps (`EvoGit.VCT.workspace_entries/1,2`) directly: no separate repo-link
  list, no separate read-only "Workspaces" section, no member picker.

  Palette item order (and therefore every keyboard index): the filtered rows
  first, then Open by Path at `action_base + 0` and Create New Project at
  `action_base + 1` (local only — creating a directory is a local-only act).

  `filter_projects/2` is the ONE search implementation, shared with
  `EvoDashWeb.ProjectsLive.Palette`'s index arithmetic.
  """
  use EvoDashWeb, :html

  alias EvoDashWeb.ProjectComponents.Workspace

  # ---------------------------------------------------------------------------
  # filter_projects/2 — Public helper used by both the component (rendering
  # the filtered list) and ProjectsLive (keyboard navigation index math).
  # ---------------------------------------------------------------------------

  @doc """
  Filters workspace entries by a search query: case-insensitive substring over
  the display `name`, the `slug`, the `point`, the `description` and every
  member's `name`/`path`. A nil/empty query matches everything; the filtered
  order is preserved.
  """
  def filter_projects(entries, search) do
    entries = if is_list(entries), do: entries, else: []

    query =
      search
      |> to_string()
      |> String.trim()
      |> String.downcase()

    if query == "" do
      entries
    else
      Enum.filter(entries, &matches?(&1, query))
    end
  end

  defp matches?(entry, query) when is_map(entry) do
    entry
    |> haystack()
    |> Enum.any?(fn value ->
      is_binary(value) and String.contains?(String.downcase(value), query)
    end)
  end

  defp matches?(_entry, _query), do: false

  defp haystack(entry) do
    member_values =
      entry
      |> Workspace.members()
      |> Enum.flat_map(fn member -> [Map.get(member, :name), Map.get(member, :path)] end)

    [
      Workspace.name(entry),
      Workspace.slug(entry),
      Map.get(entry, :slug),
      Workspace.point(entry),
      Workspace.description(entry)
      | member_values
    ]
  end

  # ---------------------------------------------------------------------------
  # menu/1 — Search input + filtered project rows + actions + footer
  # ---------------------------------------------------------------------------

  attr(:projects, :list, default: [])
  attr(:palette_search, :string, default: "")
  attr(:palette_selected_index, :integer, default: 0)
  attr(:remote, :boolean, default: false)

  def menu(assigns) do
    # Everything the template reads is computed ONCE here: the filtered rows
    # and the keyboard index base the page's Palette math mirrors.
    filtered = filter_projects(assigns.projects, assigns.palette_search)

    assigns =
      assigns
      |> assign(:filtered_projects, filtered)
      |> assign(:action_base, length(filtered))

    ~H"""
    <!-- Search input -->
    <div class="p-3 border-b border-base-300">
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
          placeholder={gettext("Search workspaces...")}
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
      <%= for {entry, i} <- Enum.with_index(@filtered_projects) do %>
        <div class="relative group">
          <button
            type="button"
            phx-click="open_workspace"
            phx-value-point={Workspace.point(entry)}
            data-workbench-project-point={Workspace.point(entry)}
            data-selected={@palette_selected_index == i}
            class="project-palette-item w-full flex items-center gap-3 px-3 py-2 min-h-[var(--row-h)] rounded-lg text-left transition-colors"
          >
            <.icon name="hero-folder" class="size-4 shrink-0" />
            <div class="min-w-0 flex-1">
              <div class="text-sm font-medium truncate">
                {Workspace.name(entry)}
              </div>
              <%= if secondary = Workspace.secondary(entry) do %>
                <div class="text-xs text-base-content/70 truncate" title={secondary}>
                  {secondary}
                </div>
              <% end %>
            </div>
          </button>
          <%!-- Forget button: a sibling of the row button (not nested) so
               clicking it never triggers the row's open_workspace action;
               phx-stop-propagation is defense in depth. Barely visible by
               default (opacity-0), appears on row hover, turns red on its
               own hover. Available on LOCAL and REMOTE nodes alike.
               zh_CN: Forget workspace → 从工作区列表中移除该工作区 --%>
          <button
            type="button"
            phx-click="forget_project"
            phx-value-point={Workspace.point(entry)}
            phx-stop-propagation
            aria-label={gettext("Forget %{name}", name: Workspace.name(entry) || "")}
            title={gettext("Forget workspace")}
            class="absolute right-1.5 top-1/2 -translate-y-1/2 p-2 rounded-md opacity-0 group-hover:opacity-100 pointer-events-none group-hover:pointer-events-auto text-base-content/60 hover:text-error hover:bg-error/10 transition-opacity"
          >
            <.icon name="hero-trash" class="size-4" />
          </button>
        </div>
      <% end %>

      <%= if @filtered_projects == [] and @palette_search != "" do %>
        <p class="text-xs text-base-content/60 px-3 py-2 text-center">
          {gettext("No matching workspaces")}
        </p>
      <% end %>

      <%= if @filtered_projects != [] do %>
        <div class="border-t border-base-300 my-1"></div>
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
    </div>

    <!-- Footer keyboard hints -->
    <div class="project-palette-footer px-3 py-2 border-t border-base-300 flex items-center gap-3 text-xs text-base-content/60">
      <span><kbd>↑↓</kbd> {gettext("Navigate")}</span>
      <span><kbd>↵</kbd> {gettext("Select")}</span>
      <span><kbd>Esc</kbd> {gettext("Close")}</span>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # open_path/1 — Path input with autocomplete (Open by Path mode)
  # ---------------------------------------------------------------------------

  attr(:path_suggestions, :list, default: [])
  attr(:tauri_detected, :boolean, default: false)
  attr(:remote, :boolean, default: false)

  def open_path(assigns) do
    ~H"""
    <!-- Header with back button -->
    <div class="flex items-center gap-2 p-3 border-b border-base-300">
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
  # new_project/1 — New project creation form (Create New mode)
  # ---------------------------------------------------------------------------

  attr(:path_suggestions, :list, default: [])
  attr(:tauri_detected, :boolean, default: false)
  attr(:remote, :boolean, default: false)

  def new_project(assigns) do
    ~H"""
    <!-- Header with back button -->
    <div class="flex items-center gap-2 p-3 border-b border-base-300">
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
end
