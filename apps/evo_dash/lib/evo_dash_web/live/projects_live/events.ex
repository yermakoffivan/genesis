defmodule EvoDashWeb.ProjectsLive.Events do
  @moduledoc """
  Event-name router for `EvoDashWeb.ProjectsLive`.
  The page keeps ONE delegating `handle_event/3` clause that calls
  `handle/3` here; this module maps every event name the page used to define to
  the cohesive support module that owns it:
    * `Events.Project` — project/palette, workspace editor, remote-node,
      project-settings, path/directory picker, `copied`/`tauri_detected`/
      `platform_info`, `restore_state` and `run_command`.
    * `Events.Task` — task form (mode/quality/agent/model selection), the task
      launch, task management (cancel / clear history / delete) and the GitHub
      issue flows, plus the overview → composer bridge (`compose_task`).
  The lists below are the ONLY place an event name is routed, so an event that
  matches neither list falls out of `handle/3` exactly as an unknown event did
  before the split (no catch-all clause is defined — the old code had none).
  """
  alias EvoDashWeb.ProjectsLive.Events.{Project, Task}

  @project_events ~w(
    workspace_details_input
    save_workspace_details
    workspace_member_input
    add_workspace_member
    remove_workspace_member
    move_workspace_member
    open_project_palette
    close_project_palette
    palette_search
    palette_mode
    open_workspace
    palette_keydown
    toggle_advanced
    select_config_tab
    create_project
    open_project
    select_project
    forget_project
    retry_remote_connection
    switch_to_local
    copied
    tauri_detected
    platform_info
    restore_state
    toggle_project_settings
    path_input
    new_project_path_input
    directory_pick
    file_pick
    file_pick_manual
    remove_staged_attachment
    run_command
  )

  @task_events ~w(
    compose_task
    task_change
    retry_model_selection
    select_provider_profile
    select_model
    select_reasoning_effort
    select_agent
    select_quality_level
    toggle_persist_agent_state
    open_github_issues
    close_github_modal
    github_filter_state
    github_fix_issue
    task_submit
    cancel_task
    clear_task_history
    delete_task
  )

  for event <- @project_events do
    def handle(unquote(event), params, socket), do: Project.handle(unquote(event), params, socket)
  end

  for event <- @task_events do
    def handle(unquote(event), params, socket), do: Task.handle(unquote(event), params, socket)
  end
end
