defmodule EvoDashWeb.ProjectsLive.RemoteView do
  @moduledoc """
  Task configuration shared by local and remote projects, and connection states
  for remote projects.

  Task Options (archive, persist agent state, Starting Node for evolve mode,
  build system) are per-run choices. Workspace Settings lives on a separate page.
  """
  use EvoDashWeb, :html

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

  @doc "Renders the per-run Task Options shared by both composers."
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
