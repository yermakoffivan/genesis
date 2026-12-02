defmodule EvoDashWeb.ProjectsLive do
  @moduledoc """
  Project-based task dashboard for launching and monitoring EvoGit tasks.

  A selected workspace has an overview, a task composer and a dedicated
  Workspace Settings surface for its details, slug and repositories.
  """
  use EvoDashWeb, :live_view

  # `Events` routes every `handle_event/3` clause to its support module; the
  # page's own helpers stay here (`Workspace`/`RemoteView` are used by the
  # template).
  alias EvoDashWeb.ProjectsLive.{
    StatePersistence,
    Assigns,
    ProjectFlow,
    RemoteView,
    AsyncLoad,
    ModelSelectionScope,
    Workspace,
    Overview,
    PhysicalPath,
    Info,
    Events
  }

  alias EvoDashWeb.{DraftScope, RemoteGateComponents, ThemeColor, WorkbenchComponent}

  attr(:build_systems, :list, default: [])
  attr(:selected, :string, default: nil)

  def build_system_select(assigns) do
    ~H"""
    <select
      name="build_system"
      form="task-form"
      class="select select-ghost select-sm bg-transparent font-medium min-w-32"
      title={gettext("Build System")}
    >
      <option value="">{gettext("No build system")}</option>
      <%= for bs <- @build_systems do %>
        <option value={to_string(bs.id)} selected={@selected == to_string(bs.id)}>
          {bs.name}
        </option>
      <% end %>
    </select>
    """
  end

  @impl true
  def mount(_params, _session, socket) do
    socket = assign(socket, :page_title, page_title(socket.assigns.live_action))

    # On the dead render (initial HTTP request), use server-based detection to
    # decide whether to redirect first-time users to /welcome. The check is
    # backed by EvoGit.Config.VersionState.onboarding_needed?/0 (which reports
    # whether the version-state file has ever been created). It runs ONLY on
    # the dead render; connected mounts skip it to avoid redirect loops.
    onboarding_needed =
      !connected?(socket) and
        if Code.ensure_loaded?(EvoGit.Config.VersionState) do
          EvoGit.Config.VersionState.onboarding_needed?()
        else
          false
        end

    if onboarding_needed do
      {:ok, push_navigate(socket, to: "/welcome")}
    else
      if connected?(socket) do
        Phoenix.PubSub.subscribe(EvoGit.PubSub, "vct")
        # Config changes (a Settings save, a CLI/MCP write, another tab) must
        # refresh the canonical picker bundle — see the `{:config_reloaded, …}`
        # handler.
        Phoenix.PubSub.subscribe(EvoGit.PubSub, "config")
        send(self(), :load_config_status)
      end

      # ZERO project-registry / task-store calls on the mount path: both the
      # VCT workspace list and the notified-terminal-id seed are loaded by the
      # connected AsyncLoad batch (AsyncLoad.maybe_spawn/2 in handle_params/3)
      # — a registry `GenServer.call` can take seconds (full-row decode) and
      # EXITS the caller on timeout/dead server, which would crash the page.
      # The empty seeds below are replaced a frame later; project
      # auto-activation is likewise deferred to that continuation
      # (maybe_auto_activate_project/1).
      projects = []

      # The warning banner can appear after the first paint. The canonical
      # picker and custom agents are seeded only by AsyncLoad, on the resolved node.
      config_status = nil

      build_systems = EvoGit.Runtime.WorktreeInitScript.build_systems()

      socket =
        assign(socket,
          active_project: nil,
          active_project_path: nil,
          # In-flight remote project activation (the path being loaded). nil
          # = no activation in flight; set by
          # ProjectFlow.spawn_remote_project_activation/2 and cleared by the
          # {:async_remote_project, ...} continuation (or the node-switch
          # state clear, which drops in-flight results from an old node).
          remote_project_loading: nil,
          workbench_project_selection: nil,
          project_palette_open: false,
          palette_search: "",
          palette_mode: :menu,
          palette_selected_index: 0,
          projects: projects,
          path_suggestions: [],
          project_settings?: false,
          model_selection: nil,
          model_selection_scope: nil,
          model_selection_ready?: false,
          model_selection_error: nil,
          provider_profiles: [],
          model_selections: [],
          selected_model_spec: nil,
          pending_model_selection: nil,
          custom_agents: [],
          selected_agent_id: nil,
          quality_level: "balanced",
          model_selection_enabled: false,
          build_systems: build_systems,
          tauri_detected: false,
          platform: "linux",
          # Browser-notification diffing state (LOCAL contexts only). The set
          # starts EMPTY and `notified_task_ids_ready?` false: notification
          # detection is skipped entirely until the async seed marks it ready —
          # scanning against an empty set would fire a notification for every
          # historical task.
          notified_task_ids: MapSet.new(),
          notified_task_ids_ready?: false,
          # Monotonic stale-guards for the async store reads.
          task_notifications_seq: 0,
          projects_seq: 0,
          # Monotonic stale-guard for the ASYNC open of a
          # typed/selected path or point. `workspace_open_requested` is the
          # VALUE whose `{:workspace_opened, …}` result is still wanted (nil
          # when nothing is in flight), and `remote_project_loading` the same
          # path for the remote-gate loading branch.
          workspace_open_seq: 0,
          workspace_open_requested: nil,
          workspace_open_scope: nil,
          # Monotonic stale-guard + in-flight marker for the async clear-history
          # batch.
          clear_history_seq: 0,
          # Monotonic stale-guard + in-flight marker for the async task launch:
          # the page spawns the start call instead of blocking on it, and the
          # result lands as a message guarded by this seq.
          task_launch_seq: 0,
          task_launching: false,
          # True when this handle_params run has no `?project=` and is on the
          # local node — the async load continuation then auto-activates the
          # newest-opened project (replaces the old synchronous mount seed).
          auto_activate_candidate?: false,
          # Prompt snapshot per attach-file picker id, taken when the native
          # file dialog opens (see handle_event("file_pick")) so the picked
          # file's text can be appended even if the user keeps typing while
          # the dialog is open.
          file_pick_bases: %{},
          # Attach-file reads in flight: `picker_id => base prompt` for every
          # pick whose file read is still running off-process (see
          # start_text_attach/3 + start_binary_attach/4). Doubles as the guard
          # the `{{:attachment_loaded, ...}}` handler keys on: a result whose
          # picker id is no longer pending was superseded by a newer pick (or
          # cleared by a node switch) and is dropped, never applied.
          attach_pending: %{},
          # Server-side-only in-memory staging of RAW attachment binaries
          # (image/audio). Never persisted (StatePersistence keeps a fixed key
          # list) and never restored across remounts/refresh/resume (a
          # documented limitation); each entry's "data" is raw binary and must
          # never be rendered, logged, or serialized — base64 encoding happens
          # only when building the task opt at submit.
          staged_attachments: [],
          # Project OVERVIEW surface (EvoDashWeb.ProjectsLive.Overview): shown
          # instead of the task composer when a project or a workspace is
          # selected and the user did not explicitly ask to compose a task.
          # `overview_draft_id` is the per-navigation 24-char Assistant
          # workbench draft id, and `overview_git`/`overview_tasks` the ASYNC
          # payload (loaded by Overview.maybe_spawn/1, never on the mount path).
          compose_task?: false,
          overview_draft_id: nil,
          overview_git: nil,
          overview_tasks: nil,
          overview_load_seq: 0,
          # `{node, exec_path}` of the last overview read: a repeat for the same
          # target never re-reads (the async continuation points call
          # Overview.maybe_spawn/1 too), a changed path does.
          overview_loaded_for: nil,
          # Physical path of the active workspace's VCT point (resolved by the
          # CORE through NodeContext.physical_path/2, never joined here) and
          # its async stale-guard/cache key. nil = not read yet, no point, or a
          # failed read (rendered as nothing).
          physical_path: nil,
          physical_path_for: nil,
          physical_path_seq: 0
        )

      socket = Assigns.assign_form_defaults(socket)

      socket =
        assign(socket,
          show_advanced: false,
          task_resume_from: "",
          task_build_system: nil,
          config_status: config_status,
          # `{config_dir, generation}` of the last `{:config_reloaded, node,
          # dir, generation}` broadcast that actually re-spawned the picker
          # batch (nil before the first one): a repeat or older generation for
          # the same config dir never spawns again. Only this page's OWN config
          # dir is ever handled (see the handler), so a foreign dir cannot
          # write this assign at all.
          config_generation: nil,
          remote?: false
        )

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    prev_node_id = socket.assigns[:current_node_id]
    prev_scope = ModelSelectionScope.current(socket.assigns)
    prev_project = get_in(socket.assigns, [:workbench_reconnect_params, "project"])
    settings? = Overview.settings?(socket.assigns)
    settings_changed? = settings? != socket.assigns.project_settings?

    # Settings belongs to the URL's selection and node, not a workbench draft.
    params = if settings?, do: Map.take(params, ~w(node project)), else: params
    project = params["project"]

    socket =
      EvoDashWeb.LiveHooks.NodeAware.assign_node(socket, params, preserve_unresolved?: true)

    node_context_changed? = prev_scope != ModelSelectionScope.current(socket.assigns)
    ready? = project_context_ready?(socket.assigns)
    current_node_id = socket.assigns.current_node_id

    socket =
      socket
      |> assign(
        project_settings?: settings?,
        page_title: page_title(socket.assigns.live_action),
        current_path: current_path(settings?, project),
        remote?: socket.assigns.current_node != node(),
        auto_activate_candidate?: not settings? and is_nil(project) and is_nil(current_node_id)
      )
      |> StatePersistence.maybe_clear_state_on_node_switch(prev_node_id, current_node_id)
      |> prepare_attachment_state(node_context_changed?, settings? and settings_changed?)
      |> assign_navigation(params)
      |> ProjectFlow.discard_stale_open()
      |> cancel_stale_project_selection(params, node_context_changed?)
      |> activate_route_selection(project, settings?, ready?)

    # The batch is scoped to the post-activation selection AND action. Crossing
    # Settings therefore needs a fresh batch even for the same selection.
    socket =
      if ready? and is_nil(socket.assigns.workbench_project_selection) and
           (node_context_changed? or settings_changed? or prev_project != project or
              is_nil(socket.assigns[:projects_load_seq])) do
        AsyncLoad.maybe_spawn(socket, prev_node_id)
      else
        socket
      end

    socket =
      if ready?, do: socket |> Overview.maybe_spawn() |> PhysicalPath.maybe_spawn(), else: socket

    socket = if settings?, do: socket, else: apply_composer_params(socket, params)
    {:noreply, socket}
  end

  defp current_path(true, project) do
    query = if present_param?(project), do: [project: project], else: []
    WorkbenchComponent.navigation_path(~p"/projects/settings", nil, query)
  end

  defp current_path(false, _project), do: ~p"/projects"

  defp prepare_attachment_state(socket, node_changed?, entering_settings?) do
    socket =
      if node_changed? or entering_settings?,
        do: assign(socket, file_pick_bases: %{}, attach_pending: %{}),
        else: socket

    socket = if node_changed?, do: assign(socket, :staged_attachments, []), else: socket
    if entering_settings?, do: assign(socket, :project_palette_open, false), else: socket
  end

  defp assign_navigation(socket, params) do
    assign(socket,
      workbench_reconnect_params:
        Map.take(
          params,
          ~w(project wb_open wb_home wb_task wb_git_branch starting_commit resume_from)
        ),
      workbench_open_requested: params["wb_open"] == "1",
      remote_project_open_requested: nil,
      workbench_idle?:
        params["wb_home"] == "1" or
          Enum.all?(~w(project starting_commit resume_from), &is_nil(params[&1])),
      compose_task?: overview_compose_task?(params),
      # Stable until the next navigation; also identifies the submitting
      # composer when an asynchronous task launch is acknowledged.
      overview_draft_id: Overview.draft_id()
    )
  end

  defp cancel_stale_project_selection(socket, params, node_changed?) do
    if params["wb_home"] != "1" or node_changed? or
         get_in(socket.assigns, [:workbench_project_selection, :requested_path]) !=
           params["project"] do
      socket
      |> cancel_async(:workbench_project_selection)
      |> assign(:workbench_project_selection, nil)
    else
      socket
    end
  end

  # Never activate through the local BEAM placeholder for a pending remote.
  defp activate_route_selection(socket, _project, _settings?, false),
    do: assign(socket, active_project: nil, active_project_path: nil)

  # Workspace points activate from memory; old paths resolve off-process and
  # the continuation patches to the canonical point on the same surface.
  defp activate_route_selection(socket, project, settings?, true) do
    cond do
      present_param?(project) ->
        socket |> activate_selection(project) |> maybe_request_open(project)

      settings? ->
        assign(socket, active_project: nil, active_project_path: nil)

      true ->
        socket
    end
  end

  defp apply_composer_params(socket, params) do
    # Preserve starting_commit from URL query param (e.g. ?starting_commit=abc123)
    socket =
      case params["starting_commit"] do
        sha when is_binary(sha) and sha != "" ->
          socket
          |> assign(:task_starting_commit, sha)
          |> use_git_task_mode()

        _ ->
          socket
      end

    # Preserve resume_from from URL query param (e.g. ?resume_from=task_id) and
    # auto-expand the Advanced Options so the user sees it is filled in. The
    # task itself is restored from its lite row by the attachment/model modules
    # — no store read happens here.
    socket =
      case params["resume_from"] do
        task_id when is_binary(task_id) and task_id != "" ->
          socket
          |> assign(:task_resume_from, task_id)
          |> assign(:show_advanced, true)

        _ ->
          socket
      end

    if socket.assigns.workbench_open_requested, do: open_project_palette(socket), else: socket
  end

  defp page_title(:settings), do: gettext("Workspace Settings")
  defp page_title(:system_dashboard), do: gettext("System Dashboard")
  defp page_title(_), do: gettext("Workspaces")

  # --- Event dispatch ----------------------------------------------------
  #
  # The whole `handle_event/3` cluster lives in
  # `EvoDashWeb.ProjectsLive.Events`, which routes every event name to
  # `Events.Project` (project/palette, remote node, project settings,
  # path/directory pickers, `run_command`) or `Events.Task` (task
  # form/mode/quality/agent/model selection, the task launch and task
  # management). This module keeps ONE delegating clause so the
  # page still answers every event through a single entry point.
  @impl true
  def handle_event(event, params, socket), do: Events.handle(event, params, socket)

  # --- PubSub Handlers ---
  #
  # Every `handle_info/2` clause lives in `EvoDashWeb.ProjectsLive.Info`; this
  # module keeps ONE catch-all so the page still answers every async result and
  # PubSub broadcast through a single delegation point.
  @impl true
  def handle_info(msg, socket), do: Info.handle(msg, socket)

  # Auto-activates the newest project once the async seed has produced
  # the projects list (replaces the old synchronous mount-time auto-load). Only
  # for a LOCAL context whose handle_params run carried no `?project=`; a
  # missing/non-existent path leaves the no-project view untouched.
  #
  # Public because `EvoDashWeb.ProjectsLive.Info`'s auto-activation calls it.
  def open_project_palette(socket) do
    if project_context_ready?(socket.assigns) do
      socket
      |> assign(:project_palette_open, true)
      |> assign(:palette_mode, :menu)
      |> assign(:palette_search, "")
      |> assign(:palette_selected_index, 0)
    else
      socket
    end
  end

  defp project_context_ready?(assigns) do
    not RemoteGateComponents.gate_active?(assigns) and
      not ModelSelectionScope.pending_remote?(assigns)
  end

  # ---------------------------------------------------------------------------
  # Project overview surface (EvoDashWeb.ProjectsLive.Overview)
  # ---------------------------------------------------------------------------

  # True when the URL explicitly asks for the task composer: `wb_task=1`, a
  # resume id or a starting commit. Anything else with a selected workspace lands
  # on the overview instead.
  defp overview_compose_task?(params) do
    params["wb_task"] == "1" or present_param?(params["resume_from"]) or
      present_param?(params["starting_commit"])
  end

  # Public because `EvoDashWeb.ProjectsLive.Events.Project`'s restore_state
  # continuation re-checks a restored draft's URL intent.
  def present_param?(value), do: is_binary(value) and String.trim(value) != ""

  # Public because `EvoDashWeb.ProjectsLive.Events.Project`'s restore_state
  # continuation skips a git-task draft's mode restore.
  def git_task_draft?(%{
        "wb_task" => "1",
        "wb_git_branch" => branch,
        "starting_commit" => commit
      })
      when is_binary(branch) and byte_size(branch) in 1..1024 and is_binary(commit),
      do: Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, commit)

  def git_task_draft?(_), do: false

  # Public because `EvoDashWeb.ProjectsLive.Info`'s async-load continuation
  # re-applies the git task mode.
  def use_git_task_mode(socket) do
    if git_task_draft?(socket.assigns.workbench_reconnect_params) do
      assign(socket,
        task_mode: "evolve_simple",
        task_mode_info: mode_info_message("evolve_simple")
      )
    else
      socket
    end
  end

  # ---------------------------------------------------------------------------
  # Workspace selection + member editor continuations
  # ---------------------------------------------------------------------------

  # Re-activating the same selection is a no-op, including when patching
  # between Settings and the composer with an in-memory task draft.
  # Info also uses this after resolving an old project path to a point.
  def activate_selection(socket, value) when is_binary(value) do
    cond do
      not present_param?(value) or value == socket.assigns[:active_project_path] ->
        socket

      not project_context_ready?(socket.assigns) ->
        socket

      true ->
        ProjectFlow.activate(socket, value)
    end
  end

  def activate_selection(socket, _value), do: socket

  # A raw OS path is only a TRANSIENT selection: it resolves to its workspace
  # off-process and the resulting continuation patches the URL to the point.
  #
  # Public because `EvoDashWeb.ProjectsLive.Events.Project`'s restore_state
  # continuation runs the same open request.
  def maybe_request_open(socket, value) do
    cond do
      not is_binary(value) or value == "" ->
        socket

      DraftScope.workspace_point?(value) ->
        socket

      not connected?(socket) ->
        socket

      not project_context_ready?(socket.assigns) ->
        socket

      true ->
        ProjectFlow.request_open(
          socket,
          value,
          gettext("Directory does not exist: %{path}", path: value)
        )
    end
  end
end
