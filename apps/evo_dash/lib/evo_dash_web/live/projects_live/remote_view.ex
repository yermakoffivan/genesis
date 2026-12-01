defmodule EvoDashWeb.ProjectsLive.RemoteView do
  @moduledoc """
  Task configuration shared by local and remote projects, and connection states
  for remote projects.

  A PROJECT is a workspace (`docs/workspace-model.md`), so this panel does not
  split by target kind any more:

    * Task Options (archive, persist agent state, Starting Node for the evolve
      mode, build system) are per-RUN choices and always render.
    * The Project Settings disclosure body is the workspace editor
      (`EvoDashWeb.ProjectComponents.project_settings_tab/1`): the project name
      and description, the ORDERED member repositories (the first one is the
      primary), its unresolved refs and its resolved `genesis.toml`. No
      repository editor is keyed off the selection string itself, and no
      `vct:` value is ever treated as an OS path.
  """
  use EvoDashWeb, :html
  attr(:active_project_path, :string, required: true)
  attr(:tauri_detected, :boolean, default: false)
  attr(:platform, :string, default: "linux")
  attr(:task_mode, :string, default: "genesis_new")
  attr(:task_node_path, :string, default: "")
  attr(:task_starting_commit, :string, default: "")
  attr(:task_resume_from, :string, default: "")
  attr(:task_archive, :boolean, default: false)
  # Persist agent state (default ON) — forwarded to task_options_tab/1, the
  # only render site of that component for BOTH local and remote views.
  attr(:persist_agent_state?, :boolean, default: true)
  attr(:build_systems, :list, default: [])
  attr(:task_build_system, :string, default: nil)
  attr(:project_config, :map, default: nil)
  attr(:worktree_script, :string, default: nil)
  attr(:commands, :map, default: %{})
  attr(:remote, :boolean, default: false)
  attr(:point, :string, default: nil, doc: "The selection's VCT link point, when known.")

  attr(:physical_path, :string,
    default: nil,
    doc: "The core-resolved physical path of the link point; nil until it lands."
  )

  attr(:inline, :boolean, default: false, doc: "Use the surrounding composer's section spacing.")

  # ── Workspace (project) state ────────────────────────────────────────────
  attr(:workspace, :map,
    default: nil,
    doc: "The loaded `EvoGit.VCT.workspace_entry()` for the selection, or nil."
  )

  attr(:workspace_name_input, :string,
    default: nil,
    doc: "The editable project name draft; nil means \"not edited yet\"."
  )

  attr(:workspace_description_input, :string, default: nil)
  attr(:workspace_member_input, :string, default: "")

  attr(:workspace_saving, :atom,
    default: nil,
    doc: ":details | :add_member | :remove_member | :reorder while a mutation runs."
  )

  attr(:project_root, :string,
    default: nil,
    doc: "The primary member's resolved OS path (the genesis.toml root), or nil."
  )

  @doc """
  Renders visible Task Options and a collapsed Project Settings disclosure.
  Both always render: the disclosure's body is the workspace editor.
  """
  def task_configuration(assigns) do
    ~H"""
    <EvoDashWeb.TaskFormComponents.task_options_tab
      mode={@task_mode}
      node_path={@task_node_path}
      starting_commit={@task_starting_commit}
      resume_from={@task_resume_from}
      archive={@task_archive}
      persist_agent_state?={@persist_agent_state?}
      build_systems={@build_systems}
      selected_build_system={@task_build_system}
    />
    <details
      id="workbench-task-settings"
      class={["group border-t border-base-300", !@inline && "mt-4"]}
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary
        id="workbench-task-settings-title"
        class="min-h-[var(--row-h)] pointer-coarse:min-h-[var(--touch-target)] cursor-pointer flex items-center gap-2 text-sm font-semibold"
      >
        <.icon name="hero-chevron-right" class="size-4 shrink-0 group-open:rotate-90" />
        {gettext("Project Settings")}
      </summary>
      <div class="pb-4">
        <EvoDashWeb.ProjectComponents.project_settings_tab
          active_project={@active_project_path}
          workspace={@workspace}
          workspace_name_input={@workspace_name_input}
          workspace_description_input={@workspace_description_input}
          workspace_member_input={@workspace_member_input}
          workspace_saving={@workspace_saving}
          project_root={@project_root}
          point={@point}
          physical_path={@physical_path}
          project_config={@project_config}
          worktree_script={@worktree_script}
          commands={@commands}
          tauri_detected={@tauri_detected}
          platform={@platform}
          remote={@remote}
        />
      </div>
    </details>
    """
  end

  # ---------------------------------------------------------------------------
  # connecting_state/1 — Spinner shown while a selected remote target is
  # connecting/bootstrapping. No project data, no task form.
  # ---------------------------------------------------------------------------

  attr(:current_node_name, :string, default: "Local")

  def connecting_state(assigns) do
    ~H"""
    <div class="flex-1 flex flex-col items-center justify-center gap-3 py-16">
      <span class="loading loading-spinner loading-lg text-info"></span>
      <p class="text-sm text-base-content/70">
        {gettext("Connecting to %{name}…", name: @current_node_name)}
      </p>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # error_state/1 — Prominent error state for a failed/disconnected remote
  # target. Shows the connection error (when the connection manager reported
  # one) plus Retry / Manage Connections / Switch to Local actions.
  # ---------------------------------------------------------------------------

  attr(:current_node_name, :string, default: "Local")
  attr(:last_error, :string, default: nil)

  def error_state(assigns) do
    ~H"""
    <div class="flex-1 flex flex-col items-center justify-center gap-4 py-16 px-4">
      <div role="alert" class="alert alert-error max-w-xl w-full">
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
        <div class="min-w-0">
          <h3 class="font-semibold text-sm">
            {gettext("Cannot connect to %{name}", name: @current_node_name)}
          </h3>
          <p class="text-sm break-words">{@last_error || gettext("Connection lost or failed")}</p>
        </div>
      </div>

      <div class="flex items-center gap-2 flex-wrap justify-center">
        <button
          type="button"
          phx-click="retry_remote_connection"
          class="btn btn-primary btn-sm gap-1.5"
        >
          <.icon name="hero-arrow-path" class="size-4" />
          {gettext("Retry")}
        </button>
        <a href="/settings?category=remote_connections" class="btn btn-ghost btn-sm gap-1.5">
          <.icon name="hero-cog-6-tooth" class="size-4" />
          {gettext("Manage Connections")}
        </a>
        <button type="button" phx-click="switch_to_local" class="btn btn-ghost btn-sm gap-1.5">
          <.icon name="hero-home" class="size-4" />
          {gettext("Switch to Local")}
        </button>
      </div>
    </div>
    """
  end
end
