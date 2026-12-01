defmodule EvoDashWeb.ProjectsLive.RemoteView do
  @moduledoc """
  Task configuration shared by local and remote projects, and connection states
  for remote projects.

  A PROJECT is a workspace (`docs/workspace-model.md`), so this panel does not
  split by target kind any more:

    * Task Options (archive, persist agent state, Starting Node for the evolve
      mode, build system) are per-RUN choices and always render.
    * The Project Settings disclosure body is ONE inline mount of
      `EvoDashWeb.WorkspaceSettingsComponent` (`dialog?={false}`, id
      `#workspace-settings-inline`). The component owns the whole workspace
      editor and loads its OWN state for `point`, so this panel forwards only
      the identity it was given (`node`, `node_id`, the selection's workspace
      POINT) and the display flags — it keeps no editor state of its own. After
      a successful mutation the component notifies the page with
      `:workspace_settings_saved`, which only refreshes the page CHROME.
  """
  use EvoDashWeb, :html

  attr(:active_project_path, :string,
    required: true,
    doc:
      "The selection's workspace POINT (`vct:///workspaces/<slug>`); the editor loads its own state from it."
  )

  attr(:node, :atom, default: node())
  attr(:node_id, :string, default: nil)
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
  attr(:remote, :boolean, default: false)

  attr(:inline, :boolean, default: false, doc: "Use the surrounding composer's section spacing.")

  attr(:show_project_settings, :boolean,
    default: false,
    doc:
      "Whether the Project Settings disclosure is open; the page owns it (`toggle_project_settings`)."
  )

  @doc """
  Renders visible Task Options and a collapsed Project Settings disclosure.
  Both always render: the disclosure's body is the inline workspace editor.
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
      open={@show_project_settings}
    >
      <summary
        id="workbench-task-settings-title"
        class="min-h-[var(--row-h)] pointer-coarse:min-h-[var(--touch-target)] cursor-pointer flex items-center gap-2 text-sm font-semibold"
        phx-click="toggle_project_settings"
      >
        <.icon name="hero-chevron-right" class="size-4 shrink-0 group-open:rotate-90" />
        {gettext("Project Settings")}
      </summary>
      <div class="pb-4">
        <.live_component
          module={EvoDashWeb.WorkspaceSettingsComponent}
          id="workspace-settings-inline"
          dialog?={false}
          node={@node}
          node_id={@node_id}
          point={@active_project_path}
          notify={:workspace_settings_saved}
          remote={@remote}
          platform={@platform}
          tauri_detected={@tauri_detected}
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
