defmodule EvoDashWeb.ProjectComponents.ProjectSettings do
  @moduledoc """
  The project SETTINGS surface — and a project IS a workspace
  (`docs/workspace-model.md` §1), so this editor manages ONE workspace:

    * `#project-workspace-details` — the editable display `name` and
      `description` plus the permanent `vct:///workspaces/<slug>` point.
    * `#project-workspace-members` — the ORDERED member repository list
      (first = primary) with move/remove/add controls.
    * the legacy `genesis.toml` / project-root / dev-command sections, scoped
      to the PRIMARY member's repository (`@project_root`).

  Public entry points: `tab/1` (composer + settings-window body, re-exported
  as `project_settings_tab/1`), `body/1` (`project_settings_body/1`) and the
  legacy accordion `panel/1` (`project_settings_panel/1`). `link_identity/1`
  is the read-only point/physical-path row (`project_link_identity/1`).

  Every attribute carries a safe default, so a page that has not loaded the
  workspace roster yet renders the disabled "Loading project…" state instead
  of crashing.
  """
  use EvoDashWeb, :html

  alias EvoDashWeb.ProjectComponents.Workspace

  @settings_attrs [
    active_project: nil,
    workspace: nil,
    workspace_name_input: nil,
    workspace_description_input: nil,
    workspace_member_input: "",
    workspace_saving: nil,
    project_root: nil,
    project_config: nil,
    project_config_mtime: nil,
    worktree_script: nil,
    commands: %{},
    tauri_detected: false,
    platform: nil,
    remote: false,
    point: nil,
    physical_path: nil,
    target: nil
  ]

  # ---------------------------------------------------------------------------
  # panel/1 — legacy collapsible settings accordion (renders only while open)
  # ---------------------------------------------------------------------------

  attr(:active_project, :string, default: nil)
  attr(:show, :boolean, default: false)
  attr(:project_config, :map, default: nil)
  attr(:project_config_mtime, :any, default: nil)

  def panel(assigns) do
    assigns = with_defaults(assigns)

    ~H"""
    <%= if @show do %>
      <div class="rounded-xl bg-base-100 border border-base-300 shadow-sm overflow-hidden">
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

        <div class="p-4 pt-2 space-y-4 border-t border-base-300">
          <.body {assigns} />
        </div>
      </div>
    <% end %>
    """
  end

  # ---------------------------------------------------------------------------
  # tab/1 — "Project Settings" tab content for the config dropdown. Renders the
  # same body as panel/1 but WITHOUT the collapsible accordion header (the
  # dropdown tab provides the framing).
  # ---------------------------------------------------------------------------

  attr(:active_project, :string, default: nil)
  attr(:workspace, :map, default: nil)
  attr(:workspace_name_input, :string, default: nil)
  attr(:workspace_description_input, :string, default: nil)
  attr(:workspace_member_input, :string, default: "")
  attr(:workspace_saving, :atom, default: nil)
  attr(:project_root, :string, default: nil)
  attr(:project_config, :map, default: nil)
  attr(:project_config_mtime, :any, default: nil)
  attr(:worktree_script, :string, default: nil)
  attr(:commands, :map, default: %{})
  attr(:tauri_detected, :boolean, default: false)
  attr(:platform, :string, default: nil)
  attr(:remote, :boolean, default: false)
  attr(:point, :string, default: nil)
  attr(:physical_path, :string, default: nil)
  attr(:target, :any, default: nil)

  def tab(assigns) do
    assigns = with_defaults(assigns)

    ~H"""
    <.link_identity point={@point} physical_path={@physical_path} />
    <div class="space-y-4">
      <.body {assigns} />
    </div>
    """
  end

  @doc """
  Compact, read-only VCT identity for the active selection: its link point
  (`vct:///…`, from the VCT registry — never computed here) and its physical
  path (`<data_dir>/vct/…`, resolved by the CORE through
  `EvoDash.NodeContext.physical_path/2`).

  Degrades to rendering NOTHING: no point means no row at all (an unlinked
  project or an older remote node), and a failed/unavailable physical-path read
  renders no physical-path row — never a placeholder or a stray label.
  """
  attr(:point, :string, default: nil)
  attr(:physical_path, :string, default: nil)

  def link_identity(assigns) do
    ~H"""
    <div
      :if={is_binary(@point) and @point != ""}
      id="project-link-identity"
      class="space-y-1.5"
    >
      <div class="bg-base-200/40 rounded-lg p-2.5 border border-base-300">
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
        class="bg-base-200/40 rounded-lg p-2.5 border border-base-300"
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

  # ---------------------------------------------------------------------------
  # body/1 — the shared settings body (workspace details, members, legacy repo
  # facts). Public: the settings window renders it directly.
  # ---------------------------------------------------------------------------

  attr(:active_project, :string, default: nil)
  attr(:workspace, :map, default: nil)
  attr(:workspace_name_input, :string, default: nil)
  attr(:workspace_description_input, :string, default: nil)
  attr(:workspace_member_input, :string, default: "")
  attr(:workspace_saving, :atom, default: nil)
  attr(:project_root, :string, default: nil)
  attr(:project_config, :map, default: nil)
  attr(:project_config_mtime, :any, default: nil)
  attr(:worktree_script, :string, default: nil)
  attr(:commands, :map, default: %{})
  attr(:tauri_detected, :boolean, default: false)
  attr(:platform, :string, default: nil)
  attr(:remote, :boolean, default: false)
  attr(:target, :any, default: nil)

  def body(assigns) do
    assigns = with_defaults(assigns)

    # Every derived value is computed ONCE per render: the template only reads
    # assigns, never re-traverses the member lists or re-sorts the commands.
    # TOTAL — a nil `workspace` degrades to the disabled loading state and a
    # nil/non-enumerable `commands` value to no rows.
    assigns =
      assigns
      |> assign(:sorted_commands, sorted_commands(assigns.commands))
      |> assign(:workspace_members, Workspace.members(assigns.workspace))
      |> assign(
        :workspace_missing,
        Workspace.missing(assigns.workspace) ++ Workspace.nested(assigns.workspace)
      )
      |> assign(:workspace_disabled?, is_nil(assigns.workspace))

    ~H"""
    <!-- Workspace details: display name + description + the permanent point -->
    <div id="project-workspace-details" class="space-y-2">
      <h3 class="text-sm font-medium flex items-center gap-2">
        <.icon name="hero-rectangle-stack" class="size-4 text-secondary" /> {gettext("Project")}
      </h3>

      <p :if={@workspace_disabled?} role="status" class="text-sm text-base-content/70">
        {gettext("Loading project…")}
      </p>

      <.form
        for={%{}}
        id="workspace-details-form"
        phx-change="workspace_details_input"
        phx-submit="save_workspace_details"
        phx-target={@target}
        class="space-y-2"
      >
        <div>
          <label class="label py-1" for="workspace-name-input">
            <span class="label-text text-sm font-medium">{gettext("Display name")}</span>
          </label>
          <input
            type="text"
            id="workspace-name-input"
            name="name"
            value={@workspace_name_input || Workspace.name(@workspace)}
            disabled={@workspace_disabled?}
            class="input input-bordered w-full text-sm"
          />
        </div>

        <div>
          <label class="label py-1" for="workspace-description-input">
            <span class="label-text text-sm font-medium">{gettext("Description")}</span>
          </label>
          <textarea
            id="workspace-description-input"
            name="description"
            rows="2"
            disabled={@workspace_disabled?}
            placeholder={gettext("Optional short description")}
            class="textarea textarea-bordered w-full text-sm"
          >{@workspace_description_input || Workspace.description(@workspace)}</textarea>
        </div>

        <div
          :if={Workspace.point(@workspace)}
          data-workspace-point={Workspace.point(@workspace)}
          class="bg-base-200/40 rounded-lg p-2.5 border border-base-300"
        >
          <p class="text-2xs text-base-content/70 font-medium uppercase tracking-wide">
            {gettext("VCT point")}
          </p>
          <p
            class="text-xs font-mono mt-0.5 truncate"
            title={Workspace.point(@workspace)}
          >
            {Workspace.point(@workspace)}
          </p>
          <p class="text-xs text-base-content/60 mt-1">
            <%!-- zh_CN: 该链接点（含末段 slug）永久固定，只有显示名称和描述可以修改。 --%>
            {gettext(
              "This point (and its slug) is permanent — only the display name and description can change."
            )}
          </p>
        </div>

        <button
          type="submit"
          class="btn btn-primary btn-sm gap-1"
          disabled={@workspace_disabled? or @workspace_saving == :details}
        >
          <.icon name="hero-check" class="size-4" />
          <%= if @workspace_saving == :details do %>
            {gettext("Saving…")}
          <% else %>
            {gettext("Save")}
          <% end %>
        </button>
      </.form>
    </div>

    <%!-- Ordered member repositories (first = primary) — the workspace's WHOLE
         codebase. No per-member writability flag and no starting-commit field:
         every member is writable and starts at its current HEAD. --%>
    <div id="project-workspace-members" class="border-t border-base-300 pt-3 space-y-2">
      <h3 class="text-sm font-medium flex items-center gap-2">
        <.icon name="hero-server-stack" class="size-4 text-secondary" /> {gettext("Repositories")}
      </h3>

      <%= if not @workspace_disabled? do %>
        <%= if @workspace_members == [] do %>
          <div
            id="workspace-no-members"
            class="border-2 border-dashed border-base-300 rounded-lg p-4 text-center text-base-content/60"
          >
            <.icon name="hero-server-stack" class="size-6 mx-auto mb-1 opacity-30" />
            <p class="text-xs font-medium">{gettext("No repositories yet")}</p>
            <p class="text-xs">{gettext("Add a repository to start using this project.")}</p>
          </div>
        <% else %>
          <% last_index = length(@workspace_members) - 1 %>
          <ul class="space-y-1.5">
            <%= for {member, index} <- Enum.with_index(@workspace_members) do %>
              <li
                data-workspace-member-id={Workspace.member_id(member)}
                class="bg-base-100 rounded-lg p-2.5 border border-base-300 flex flex-col gap-1"
              >
                <div class="flex items-center gap-2 min-w-0">
                  <span class={[
                    "badge badge-sm shrink-0",
                    Workspace.member_role(member) == "primary" && "badge-primary",
                    Workspace.member_role(member) != "primary" && "badge-ghost"
                  ]}>
                    {role_label(member)}
                  </span>
                  <span class="text-sm font-medium truncate">
                    {Workspace.member_label(member)}
                  </span>
                  <span class="ml-auto flex items-center gap-0.5 shrink-0">
                    <button
                      type="button"
                      phx-click="move_workspace_member"
                      phx-target={@target}
                      phx-value-member-id={Workspace.member_id(member)}
                      phx-value-direction="up"
                      disabled={index == 0 or @workspace_saving != nil}
                      aria-label={gettext("Move up")}
                      title={gettext("Move up")}
                      class="btn btn-ghost btn-xs btn-square"
                    >
                      <.icon name="hero-arrow-up" class="size-3" />
                    </button>
                    <button
                      type="button"
                      phx-click="move_workspace_member"
                      phx-target={@target}
                      phx-value-member-id={Workspace.member_id(member)}
                      phx-value-direction="down"
                      disabled={index == last_index or @workspace_saving != nil}
                      aria-label={gettext("Move down")}
                      title={gettext("Move down")}
                      class="btn btn-ghost btn-xs btn-square"
                    >
                      <.icon name="hero-arrow-down" class="size-3" />
                    </button>
                    <button
                      type="button"
                      phx-click="remove_workspace_member"
                      phx-target={@target}
                      phx-value-member-id={Workspace.member_id(member)}
                      disabled={length(@workspace_members) <= 1 or @workspace_saving != nil}
                      aria-label={gettext("Remove repository")}
                      title={gettext("Remove repository")}
                      class="btn btn-ghost btn-xs btn-square text-error"
                    >
                      <.icon name="hero-trash" class="size-3" />
                    </button>
                  </span>
                </div>
                <%= if detail = Workspace.member_detail(member) do %>
                  <span class="text-xs font-mono text-base-content/70 truncate" title={detail}>
                    {detail}
                  </span>
                <% end %>
              </li>
            <% end %>
          </ul>
        <% end %>

        <%= for ref <- @workspace_missing do %>
          <% ref_text = Workspace.ref_string(ref) %>
          <div
            data-workspace-missing={ref_text}
            class="flex items-center gap-2 min-w-0 bg-base-200/40 rounded-lg px-2.5 py-2 border border-base-300"
          >
            <.icon name="hero-question-mark-circle" class="size-4 shrink-0 text-warning" />
            <span
              class="text-xs font-mono text-base-content/70 truncate min-w-0 flex-1"
              title={ref_text}
            >
              {ref_text}
            </span>
            <span class="badge badge-warning badge-sm shrink-0">
              <%!-- zh_CN: Repository unavailable → 仓库不可用（该成员引用解析不到任何链接） --%>
              {gettext("Repository unavailable")}
            </span>
          </div>
        <% end %>

        <form
          id="workspace-member-add"
          phx-change="workspace_member_input"
          phx-submit="add_workspace_member"
          phx-target={@target}
          class="flex items-start gap-2"
        >
          <div class="flex-1 min-w-0">
            <label class="label py-1" for="workspace-member-input">
              <span class="label-text text-sm font-medium">
                <%!-- zh_CN: 添加仓库：填绝对路径，或已有的 vct:///projects/… 链接点 --%>
                {gettext("Add repository")}
              </span>
            </label>
            <input
              type="text"
              id="workspace-member-input"
              name="member"
              value={@workspace_member_input}
              disabled={@workspace_saving != nil}
              placeholder={gettext("Absolute path or vct:///projects/…")}
              class="input input-bordered input-sm w-full font-mono text-sm"
            />
            <p class="text-xs text-base-content/60 mt-1">
              <%!-- zh_CN: 新的绝对路径会自动注册为一个仓库链接，并成为本项目的成员。 --%>
              {gettext("A new absolute path is registered automatically.")}
            </p>
          </div>
          <%!-- zh_CN: 浏览… = open the native directory picker; the hand-typed
               input above keeps working and nothing is auto-submitted. --%>
          <button
            :if={!@remote}
            type="button"
            id="workspace-member-browse"
            class="btn btn-sm btn-ghost gap-1 shrink-0 self-start mt-6"
            phx-hook="DirectoryPicker"
            phx-target={@target}
            data-picker-id="workspace_member"
            phx-click="pick_member_directory"
            phx-value-picker-id="workspace_member"
            disabled={@workspace_saving != nil}
          >
            <.icon name="hero-folder-open" class="size-4" /> {gettext("Browse…")}
          </button>
          <button
            type="submit"
            class="btn btn-outline btn-sm gap-1 shrink-0 self-start mt-6"
            disabled={@workspace_saving != nil}
          >
            <.icon name="hero-plus" class="size-4" /> {gettext("Add repository")}
          </button>
        </form>
      <% end %>
    </div>

    <!-- genesis.toml status (primary member) -->
    <div class="border-t border-base-300 pt-3 space-y-2">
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

      <!-- Project Root (the PRIMARY member's repository) -->
      <div class="bg-base-200/40 rounded-lg p-2.5 border border-base-300">
        <p class="text-2xs text-base-content/70 font-medium uppercase tracking-wide">
          {gettext("Project Root")}
        </p>
        <p class="text-xs font-mono mt-0.5 truncate" title={@project_root}>
          {@project_root || gettext("Not available")}
        </p>
      </div>

      <%= if @worktree_script do %>
        <div class="bg-base-200/40 rounded-lg p-2.5 border border-base-300">
          <p class="text-2xs text-base-content/70 font-medium uppercase tracking-wide">
            {gettext("Worktree Init Script")}
          </p>
          <p class="text-xs font-mono mt-0.5">{@worktree_script}</p>
        </div>
      <% end %>
    </div>

    <!-- Dev Commands -->
    <%= if @sorted_commands != [] do %>
      <div class="border-t border-base-300 pt-3">
        <h3 class="text-base font-semibold flex items-center gap-2 mb-2">
          <.icon name="hero-terminal" class="size-4 text-secondary" /> {gettext("Dev Commands")}
          <.tip text={
            gettext("Quick shortcuts for common development commands. Click Run to execute.")
          } />
        </h3>
        <div class="space-y-1.5">
          <%= for {name, cmd} <- @sorted_commands do %>
            <div class="flex items-center gap-2 bg-base-200/40 rounded-lg p-2 border border-base-300 border-l-2 border-l-accent/40">
              <span class="badge badge-accent badge-sm font-mono">{name}</span>
              <span class="text-xs font-mono flex-1 truncate">{cmd}</span>
              <button
                class="btn btn-ghost btn-sm"
                phx-click="run_command"
                phx-target={@target}
                phx-value-command={name}
              >
                <.icon name="hero-play" class="size-3" /> {gettext("Run")}
              </button>
            </div>
          <% end %>
        </div>
      </div>
    <% end %>
    """
  end

  # A member's role badge copy. zh_CN: Primary → 主仓库（工作区默认仓库）;
  # Member → 成员仓库
  defp role_label(member) do
    if Workspace.member_role(member) == "primary" do
      gettext("Primary")
    else
      gettext("Member")
    end
  end

  # Every non-retired settings attribute, so `panel/1` can render `body/1`
  # without threading each one by hand.
  defp with_defaults(assigns) do
    Enum.reduce(@settings_attrs, assigns, fn {key, default}, acc ->
      case Map.fetch(acc, key) do
        {:ok, _value} -> acc
        :error -> Map.put(acc, key, default)
      end
    end)
  end

  # Dev-command pairs in a stable (sorted) order — TOTAL over any input shape.
  defp sorted_commands(commands) when is_map(commands), do: Enum.sort(commands)
  defp sorted_commands(commands) when is_list(commands), do: Enum.sort(commands)
  defp sorted_commands(_commands), do: []
end
