defmodule EvoDashWeb.ProjectComponents.ProjectSettings do
  @moduledoc """
  The always-expanded settings panels for ONE workspace (which groups one or
  more projects, per `docs/workspace-model.md` §1):

    * `#project-workspace-details` — the editable display `name` and
      `description` plus the editable `slug` (`#workspace-slug-input`) and the
      `vct:///workspaces/<slug>` point it composes.
    * `#project-workspace-members` — the ORDERED member repository list
      (first = primary) with move/remove/add controls.
    * `#project-primary-repo-config` and `#project-dev-commands` — the
      `genesis.toml` facts and dev commands of the PRIMARY member's repository
      (`@project_root`).

  Public entry point: `body/1` (re-exported as `project_settings_body/1`), the
  ONE live editor markup source, rendered by
  `EvoDashWeb.WorkspaceSettingsComponent` with `target={@myself}`.
  The host provides the page heading and owns editor state and events.

  Every attribute carries a safe default, so a page that has not loaded the
  workspace roster yet renders the disabled "Loading workspace…" state instead
  of crashing.
  """
  use EvoDashWeb, :html

  alias EvoDashWeb.ProjectComponents.Workspace

  @settings_attrs [
    active_project: nil,
    workspace: nil,
    workspace_name_input: nil,
    workspace_slug_input: nil,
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
    target: nil
  ]

  attr(:active_project, :string, default: nil)
  attr(:workspace, :map, default: nil)
  attr(:workspace_name_input, :string, default: nil)
  attr(:workspace_slug_input, :string, default: nil)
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
    members = Workspace.members(assigns.workspace)

    assigns =
      assigns
      |> assign(:sorted_commands, sorted_commands(assigns.commands))
      |> assign(:workspace_point, Workspace.point(assigns.workspace))
      |> assign(:workspace_members, Enum.with_index(members))
      |> assign(:member_count, length(members))
      |> assign(
        :workspace_missing,
        Workspace.missing(assigns.workspace) ++ Workspace.nested(assigns.workspace)
      )
      |> assign(:workspace_disabled?, is_nil(assigns.workspace))

    ~H"""
    <div class="min-w-0 space-y-4">
      <.panel
        id="project-workspace-details"
        icon="hero-rectangle-stack"
        title={gettext("Workspace details")}
      >
        <p :if={@workspace_disabled?} role="status" class="px-4 py-3 text-sm text-base-content/70">
          {gettext("Loading workspace…")}
        </p>

        <.form
          for={%{}}
          id="workspace-details-form"
          phx-change="workspace_details_input"
          phx-submit="save_workspace_details"
          phx-target={@target}
          class="divide-y divide-base-300"
        >
          <div class="grid gap-1.5 px-4 py-3 sm:grid-cols-[10rem_minmax(0,1fr)] sm:items-center sm:gap-4">
            <label class="text-sm font-medium" for="workspace-name-input">
              {gettext("Display name")}
            </label>
            <input
              type="text"
              id="workspace-name-input"
              name="name"
              value={@workspace_name_input || Workspace.name(@workspace)}
              disabled={@workspace_disabled?}
              class="input input-bordered input-sm w-full min-w-0 text-sm"
            />
          </div>

          <div class="grid gap-1.5 px-4 py-3 sm:grid-cols-[10rem_minmax(0,1fr)] sm:items-start sm:gap-4">
            <label class="text-sm font-medium sm:pt-1.5" for="workspace-description-input">
              {gettext("Description")}
            </label>
            <textarea
              id="workspace-description-input"
              name="description"
              rows="2"
              disabled={@workspace_disabled?}
              placeholder={gettext("Optional short description")}
              class="textarea textarea-bordered textarea-sm w-full min-w-0 resize-y text-sm"
            >{@workspace_description_input || Workspace.description(@workspace)}</textarea>
          </div>

          <div class="grid gap-1.5 px-4 py-3 sm:grid-cols-[10rem_minmax(0,1fr)] sm:items-center sm:gap-4">
            <label class="text-sm font-medium" for="workspace-slug-input">
              {gettext("Slug")}
            </label>
            <input
              type="text"
              id="workspace-slug-input"
              name="slug"
              value={@workspace_slug_input || Workspace.slug(@workspace)}
              disabled={@workspace_disabled? or not is_nil(@workspace_saving)}
              class="input input-bordered input-sm w-full min-w-0 font-mono text-sm"
            />
          </div>

          <dl
            :if={@workspace_point}
            data-workspace-point={@workspace_point}
            class="grid gap-1.5 px-4 py-3 sm:grid-cols-[10rem_minmax(0,1fr)] sm:gap-4"
          >
            <dt class="text-sm font-medium">{gettext("VCT point")}</dt>
            <dd class="min-w-0 space-y-1">
              <p class="text-xs font-mono leading-5 [overflow-wrap:anywhere]" title={@workspace_point}>
                {@workspace_point}
              </p>
              <p class="text-xs text-base-content/70">
                <%!-- zh_CN: 修改上面的 slug 会同时更新这个 VCT 点（vct:///workspaces/…）以及所有关联到该工作区的任务。 --%>
                {gettext("Changing the slug updates this VCT point and the tasks linked to it.")}
              </p>
            </dd>
          </dl>

          <div class="flex justify-end px-4 py-2.5">
            <button
              type="submit"
              class="btn btn-primary btn-sm rounded-lg gap-1.5"
              disabled={@workspace_disabled? or @workspace_saving == :details}
            >
              <.icon name="hero-check" class="size-4" />
              <%= if @workspace_saving == :details do %>
                {gettext("Saving…")}
              <% else %>
                {gettext("Save")}
              <% end %>
            </button>
          </div>
        </.form>
      </.panel>

      <%!-- Ordered member repositories (first = primary): every member is
           writable and starts at its current HEAD. --%>
      <.panel
        id="project-workspace-members"
        icon="hero-server-stack"
        title={gettext("Repositories")}
        description={gettext("The first repository in the list is the primary repository.")}
      >
        <div :if={not @workspace_disabled?} class="divide-y divide-base-300">
          <%= if @workspace_members == [] do %>
            <div id="workspace-no-members" class="px-4 py-3 text-sm text-base-content/70">
              <p class="font-medium">{gettext("No repositories yet")}</p>
              <p class="mt-0.5 text-xs">
                <%!-- zh_CN: 这里的 "this workspace" 指工作区（不是单个仓库） --%>
                {gettext("Add a repository to start using this workspace.")}
              </p>
            </div>
          <% else %>
            <ol class="divide-y divide-base-300">
              <li
                :for={{member, index} <- @workspace_members}
                data-workspace-member-id={Workspace.member_id(member)}
                class="flex items-center gap-2 px-4 py-2.5 sm:gap-4"
              >
                <div class="min-w-0 flex-1">
                  <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
                    <span
                      class="min-w-0 truncate text-sm font-medium"
                      title={Workspace.member_label(member)}
                    >
                      {Workspace.member_label(member)}
                    </span>
                    <span class={[
                      "shrink-0 rounded-full px-2 py-0.5 text-xs font-medium",
                      if(Workspace.member_role(member) == "primary",
                        do: "bg-primary/10 text-primary",
                        else: "bg-base-content/5 text-base-content/80"
                      )
                    ]}>
                      {role_label(member)}
                    </span>
                  </div>
                  <%= if detail = Workspace.member_detail(member) do %>
                    <p class="mt-0.5 truncate font-mono text-xs text-base-content/70" title={detail}>
                      {detail}
                    </p>
                  <% end %>
                </div>
                <div class="flex shrink-0 items-center gap-0.5">
                  <button
                    type="button"
                    phx-click="move_workspace_member"
                    phx-target={@target}
                    phx-value-member-id={Workspace.member_id(member)}
                    phx-value-direction="up"
                    disabled={index == 0 or @workspace_saving != nil}
                    aria-label={gettext("Move up")}
                    title={gettext("Move up")}
                    class="btn btn-ghost btn-sm btn-square rounded-lg"
                  >
                    <.icon name="hero-arrow-up" class="size-4" />
                  </button>
                  <button
                    type="button"
                    phx-click="move_workspace_member"
                    phx-target={@target}
                    phx-value-member-id={Workspace.member_id(member)}
                    phx-value-direction="down"
                    disabled={index == @member_count - 1 or @workspace_saving != nil}
                    aria-label={gettext("Move down")}
                    title={gettext("Move down")}
                    class="btn btn-ghost btn-sm btn-square rounded-lg"
                  >
                    <.icon name="hero-arrow-down" class="size-4" />
                  </button>
                  <button
                    type="button"
                    phx-click="remove_workspace_member"
                    phx-target={@target}
                    phx-value-member-id={Workspace.member_id(member)}
                    disabled={@member_count <= 1 or @workspace_saving != nil}
                    aria-label={gettext("Remove repository")}
                    title={gettext("Remove repository")}
                    class="btn btn-ghost btn-sm btn-square rounded-lg text-error"
                  >
                    <.icon name="hero-trash" class="size-4" />
                  </button>
                </div>
              </li>
            </ol>
          <% end %>

          <%= for ref <- @workspace_missing do %>
            <% ref_text = Workspace.ref_string(ref) %>
            <div
              data-workspace-missing={ref_text}
              class="flex flex-wrap items-center gap-x-2 gap-y-1 px-4 py-2.5"
            >
              <.icon name="hero-question-mark-circle" class="size-4 shrink-0 text-warning" />
              <span
                class="min-w-0 flex-1 font-mono text-xs text-base-content/80 [overflow-wrap:anywhere]"
                title={ref_text}
              >
                {ref_text}
              </span>
              <span class="badge badge-warning badge-soft badge-sm rounded-full">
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
            class="space-y-1.5 px-4 py-3"
          >
            <label class="block text-sm font-medium" for="workspace-member-input">
              <%!-- zh_CN: 添加仓库：填绝对路径，或已有的 vct:///projects/… 链接点 --%>
              {gettext("Add repository")}
            </label>
            <div class="flex flex-wrap items-center gap-2">
              <input
                type="text"
                id="workspace-member-input"
                name="member"
                value={@workspace_member_input}
                disabled={@workspace_saving != nil}
                placeholder={gettext("Absolute path or vct:///projects/…")}
                aria-describedby="workspace-member-input-hint"
                class="input input-bordered input-sm min-w-0 grow basis-full font-mono text-sm sm:basis-40"
              />
              <%!-- zh_CN: 浏览… = open the native directory picker; the hand-typed
                   input above keeps working and nothing is auto-submitted. --%>
              <button
                :if={!@remote}
                type="button"
                id="workspace-member-browse"
                class="btn btn-sm btn-ghost rounded-lg gap-1.5"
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
                class="btn btn-soft btn-sm rounded-lg gap-1.5"
                disabled={@workspace_saving != nil}
              >
                <.icon name="hero-plus" class="size-4" /> {gettext("Add repository")}
              </button>
            </div>
            <p id="workspace-member-input-hint" class="text-xs text-base-content/70">
              <%!-- zh_CN: 新的绝对路径会自动注册为一个仓库链接，并成为本项目的成员。 --%>
              {gettext("A new absolute path is registered automatically.")}
            </p>
          </form>
        </div>
      </.panel>

      <.panel
        id="project-primary-repo-config"
        icon="hero-document-text"
        title={gettext("Primary repository configuration")}
      >
        <p class="flex items-center gap-2 px-4 py-2.5 text-sm">
          <%= if @project_config do %>
            <.icon name="hero-check-circle" class="size-4 shrink-0 text-success" />
            <span>{gettext("genesis.toml found — using project settings")}</span>
          <% else %>
            <.icon name="hero-information-circle" class="size-4 shrink-0 text-base-content/70" />
            <span class="text-base-content/70">
              {gettext("No genesis.toml — using global defaults")}
            </span>
          <% end %>
        </p>

        <dl class="divide-y divide-base-300 border-t border-base-300">
          <.fact label={gettext("Project Root")} title={@project_root}>
            {@project_root || gettext("Not available")}
          </.fact>
          <.fact :if={@worktree_script} label={gettext("Worktree Init Script")}>
            {@worktree_script}
          </.fact>
        </dl>
      </.panel>

      <.panel
        :if={@sorted_commands != []}
        id="project-dev-commands"
        icon="hero-terminal"
        title={gettext("Dev Commands")}
        description={
          gettext("Quick shortcuts for common development commands. Click Run to execute.")
        }
      >
        <ul class="divide-y divide-base-300">
          <li :for={{name, cmd} <- @sorted_commands} class="flex items-center gap-3 px-4 py-2.5">
            <div class="min-w-0 flex-1">
              <p class="truncate font-mono text-sm font-medium" title={name}>{name}</p>
              <p class="mt-0.5 truncate font-mono text-xs text-base-content/70" title={cmd}>{cmd}</p>
            </div>
            <button
              type="button"
              class="btn btn-sm btn-ghost rounded-lg gap-1.5 shrink-0"
              phx-click="run_command"
              phx-target={@target}
              phx-value-command={name}
            >
              <.icon name="hero-play" class="size-4" /> {gettext("Run")}
            </button>
          </li>
        </ul>
      </.panel>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:icon, :string, required: true)
  attr(:title, :string, required: true)
  attr(:description, :string, default: nil)
  slot(:inner_block, required: true)

  defp panel(assigns) do
    ~H"""
    <section
      id={@id}
      aria-labelledby={@id <> "-title"}
      class="min-w-0 rounded-lg border border-base-300 bg-base-100"
    >
      <header class="flex items-start gap-2.5 border-b border-base-300 px-4 py-3">
        <.icon name={@icon} class="mt-0.5 size-4 shrink-0 text-base-content/70" />
        <div class="min-w-0">
          <h2 id={@id <> "-title"} class="text-sm font-semibold leading-5">{@title}</h2>
          <p :if={@description} class="mt-0.5 text-xs text-base-content/70">{@description}</p>
        </div>
      </header>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr(:label, :string, required: true)
  attr(:title, :string, default: nil)
  slot(:inner_block, required: true)

  defp fact(assigns) do
    ~H"""
    <div class="grid gap-1.5 px-4 py-2.5 sm:grid-cols-[10rem_minmax(0,1fr)] sm:gap-4">
      <dt class="text-sm font-medium">{@label}</dt>
      <dd class="min-w-0 font-mono text-xs leading-5 [overflow-wrap:anywhere]" title={@title}>
        {render_slot(@inner_block)}
      </dd>
    </div>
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

  # Every settings attribute, so `body/1` can render without threading each
  # optional assign by hand.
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
