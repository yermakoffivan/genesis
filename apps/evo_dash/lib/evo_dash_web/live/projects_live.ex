defmodule EvoDashWeb.ProjectsLive do
  @moduledoc """
  Project-based task dashboard for launching and monitoring EvoGit tasks.

  Users open a repository, and the dashboard auto-detects the task mode
  (genesis or evolve). Displays active tasks with live logs and inline
  project settings (the project's repository members).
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
    GitHub,
    AsyncLoad,
    ModelSelectionScope,
    Workspace,
    Overview,
    PhysicalPath,
    Info,
    Events
  }

  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ThemeColor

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
    title =
      if socket.assigns.live_action == :system_dashboard,
        do: gettext("System Dashboard"),
        else: gettext("Projects")

    socket = assign(socket, :page_title, title)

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
      # VCT project list and the notified-terminal-id seed are loaded by the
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
          show_project_settings: false,
          project_config: nil,
          # Mtime of the active project's genesis.toml captured WITH
          # `project_config`: the task-broadcast debounce compares it against a
          # cheap File.stat before deciding to re-parse (never re-parses
          # unchanged settings). nil = not read yet / no file.
          project_config_mtime: nil,
          worktree_script: nil,
          commands: %{},
          # ONE workspace editor state (`EvoDashWeb.ProjectComponents` →
          # project_settings): the pending name/description drafts (nil = use the
          # stored value), the ordered-member input and the OFF-PROCESS save
          # marker. `workspace_saving` is one of nil | :details | :add_member |
          # :remove_member | :reorder and both disables the controls and names the
          # action in flight.
          workspace_name_input: nil,
          workspace_description_input: nil,
          workspace_member_input: "",
          workspace_saving: nil,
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
          # Monotonic stale-guard for the ASYNC workspace editor mutations
          # (details / add / remove / reorder). ONE seq for the whole editor:
          # each spawn bumps it and every result is dropped unless it is the
          # newest, so a burst of clicks can never apply an older shape.
          workspace_save_seq: 0,
          # Monotonic stale-guard + in-flight markers for the ASYNC open of a
          # typed/selected path or point. `workspace_open_requested` is the
          # VALUE whose `{:workspace_opened, …}` result is still wanted (nil
          # when nothing is in flight), and `remote_project_loading` the same
          # path for the remote-gate loading branch.
          workspace_open_seq: 0,
          workspace_open_requested: nil,
          # Monotonic stale-guard for the async clear-history batch.
          clear_history_seq: 0,
          # Monotonic stale-guards + in-flight markers for the two async
          # foreground operations the page no longer blocks on: a
          # project-configured command (`run_command`, up to 30 s) and the
          # task launch itself. Both results land as messages guarded by these
          # seqs.
          command_seq: 0,
          command_running: nil,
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
          # GitHub issue integration: async-detected upstream status, issues
          # modal state, and the issue number whose markdown is being fetched
          # (per-row "Fix" spinner). All GitHub data access is async via
          # EvoDashWeb.ProjectsLive.GitHub — never on the page-load path.
          github_status: nil,
          github_modal_open: false,
          github_issues: GitHub.idle_issues(),
          github_fixing: nil,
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
          # Physical path of the active project's VCT point (resolved by the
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
          config_tab: "task_options",
          remote?: false
        )

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    prev_node_id = socket.assigns[:current_node_id]
    prev_scope = ModelSelectionScope.current(socket.assigns)

    # NOTE: `remote?` must be derived from the socket AFTER `assign_node/2`
    # re-assigns `current_node` — computing it inside the pipe from the outer
    # `socket` variable would read the PRE-assign_node value, so a page load at
    # a connected `?node=` URL would render the error gate on the first pass.
    socket =
      EvoDashWeb.LiveHooks.NodeAware.assign_node(socket, params, preserve_unresolved?: true)

    socket = assign(socket, :current_path, ~p"/projects")

    socket = assign(socket, :remote?, socket.assigns.current_node != node())

    node_context_changed? = prev_scope != ModelSelectionScope.current(socket.assigns)

    # Auto-activation candidate: no `?project=` in the URL and a LOCAL context.
    # The actual activation runs in the AsyncLoad continuation once the projects
    # have been loaded (maybe_auto_activate_project/1) — the mount seeds no
    # projects, so nothing can be activated synchronously here.
    socket =
      assign(
        socket,
        :auto_activate_candidate?,
        is_nil(params["project"]) and is_nil(socket.assigns[:current_node_id])
      )

    # Node-aware refresh (custom agents + model-selection script state,
    # canonical provider/model/reasoning picker, remote
    # project config, and projects) now runs in ONE
    # async task so the LiveView process never blocks on cross-node RPCs —
    # see EvoDashWeb.ProjectsLive.AsyncLoad. The spawn sits after the
    # node-switch clearing and the project-activation block below so it
    # captures the post-clear, post-activation active project path; mount/3
    # already seeded every affected assign with safe defaults, and the async
    # result (a stale-guarded
    # `{:async_project_load, node, prev_node_id, path, results}` message)
    # overrides them a frame later.

    # Each node context (local + each remote target) has its own persisted
    # dashboard state; switching nodes clears the client-side state and
    # re-persists it under the new node key so no state leaks across nodes.
    socket =
      StatePersistence.maybe_clear_state_on_node_switch(
        socket,
        prev_node_id,
        socket.assigns[:current_node_id]
      )

    # Attach-file flow: the prompt snapshot taken when the file dialog opened
    # (file_pick_bases) is per-node client state — clear it alongside the
    # other client state on node switches (mirrors the StatePersistence
    # clearing above; that module owns task_prompt and friends, this assign
    # is LiveView-local). The GitHub issue state is per-node too: a stale
    # :ok status from the previous node must never render the GitHub button
    # for the wrong node (results are stale-guarded on node, but an already
    # resolved status would survive the switch otherwise).
    socket =
      if node_context_changed? do
        socket
        |> assign(:file_pick_bases, %{})
        # An in-flight attach read belongs to the previous node, so its result
        # must not be applied here once it lands.
        |> assign(:attach_pending, %{})
        # Staged raw attachment binaries are per-node client state too — drop
        # them alongside the other state on node switches (raw "data" bytes
        # must never leak across node contexts).
        |> assign(:staged_attachments, [])
        |> assign(:remote_project_loading, nil)
        # An in-flight open / workspace edit belongs to the previous node: its
        # result must never activate a project (or rewrite a member list) on
        # the newly viewed node.
        |> assign(:workspace_open_requested, nil)
        |> assign(:workspace_saving, nil)
        |> assign(:workspace_name_input, nil)
        |> assign(:workspace_description_input, nil)
        |> assign(:workspace_member_input, "")
        |> assign(:github_status, nil)
        |> assign(:github_modal_open, false)
        |> assign(:github_issues, GitHub.idle_issues())
        |> assign(:github_fixing, nil)
      else
        socket
      end

    # The project param of the PREVIOUS navigation, captured before the assign
    # below: Activation/carried-over state is keyed on whether the selection
    # actually changed.
    prev_reconnect_params = socket.assigns[:workbench_reconnect_params] || %{}
    prev_project_param = prev_reconnect_params["project"]

    socket =
      assign(socket,
        workbench_reconnect_params:
          Map.take(
            params,
            ~w(project wb_open wb_home wb_task wb_git_branch starting_commit resume_from)
          ),
        workbench_open_requested: params["wb_open"] == "1",
        # Navigation supersedes an explicit remote open, including closing
        # the last tab while the same project's activation is still in flight.
        remote_project_open_requested: nil,
        workbench_idle?:
          params["wb_home"] == "1" or
            Enum.all?(~w(project starting_commit resume_from), &is_nil(params[&1])),
        # Overview surface (EvoDashWeb.ProjectsLive.Overview): an explicit
        # compose/resume intent in the URL keeps the task composer, and every
        # navigation mints a FRESH Assistant workbench draft id (handle_params
        # does not re-run on the async re-renders, so the link stays stable for
        # the page's lifetime).
        compose_task?: overview_compose_task?(params),
        overview_draft_id: Overview.draft_id()
      )

    project_path = params["project"]

    socket =
      if params["wb_home"] != "1" or node_context_changed? or
           get_in(socket.assigns, [:workbench_project_selection, :requested_path]) != project_path do
        socket
        |> cancel_async(:workbench_project_selection)
        |> assign(:workbench_project_selection, nil)
      else
        socket
      end

    # An in-flight activation cannot select a project after navigation has
    # moved back to another project (including the already active one).
    socket =
      if socket.assigns.remote_project_loading != project_path,
        do: assign(socket, :remote_project_loading, nil),
        else: socket

    # The `?project=` value is the page's SELECTION: normally a workspace
    # point (`vct:///workspaces/<slug>`), transiently a raw OS path while it is
    # being resolved (a palette "open by path", a hand-typed URL, a Review
    # "continue task" landing).
    #
    # Under the phase-2 workspace-as-project model a path and a point are the
    # SAME selection type, and LOCAL and REMOTE open run the SAME flow
    # (`EvoDash.NodeContext` is node-aware, so `WorkspaceEdit.resolve_open/2`
    # answers on either side):
    #
    #   1. `ProjectFlow.activate/2` — the pure half, from the already-loaded
    #      roster: it assigns the selection, resets the workspace editor drafts
    #      and re-reads a LOCAL primary member's `genesis.toml`. No RPC.
    #   2. `ProjectFlow.request_open/3` — for a raw path only, OFF-process: the
    #      core resolves (or creates) the workspace that owns it and replies
    #      `{{:workspace_opened, seq, node, value}, result}`, whose handler
    #      reloads the roster and `push_patch`es to the resulting POINT, which
    #      re-enters handle_params. It dedupes on the same in-flight value, so a
    #      repeat run (overview ↔ composer) never re-spawns.
    #
    # A workspace point needs no resolution. Nothing is requested while the
    # viewed target is pending/connecting — its resolution would fail — and a
    # page that is not connected yet only seeds the assigns (the spawn's reply
    # goes to the calling process, so a dead-render spawn is always lost).
    socket =
      case project_path do
        value when is_binary(value) and value != "" ->
          socket
          |> activate_selection(value)
          |> maybe_request_open(value)

        _ ->
          # No project in URL — the newest-opened workspace is auto-activated by
          # the async load continuation once the roster lands (see
          # maybe_auto_activate_project/1). Nothing to load here.
          socket
      end

    # Spawn the grouped async node-aware load (custom agents, model profiles,
    # remote project config, projects + the notified-terminal-id seed —
    # see the comment above and EvoDashWeb.ProjectsLive.AsyncLoad). The spawn
    # runs AFTER the node-switch state clearing AND the project-activation
    # block above, so it captures the post-clear, post-activation active
    # project path — the identity the AsyncLoad stale-guard compares against,
    # so a result spawned for the very activation that just happened is never
    # dropped as "stale" (and a remote→local switch can never keep a remote
    # node's model profiles/projects after a local project activates).
    socket =
      if is_nil(socket.assigns.workbench_project_selection) and
           (node_context_changed? or prev_project_param != project_path or
              is_nil(socket.assigns[:projects_load_seq])) do
        AsyncLoad.maybe_spawn(socket, prev_node_id)
      else
        socket
      end

    # Project overview payload (git snapshot + recent tasks), spawned AFTER the
    # activation/project-resolution blocks above so it captures the settled
    # execution path. Off-process, and a no-op when the overview is not visible
    # or this exact `{node, path}` was already loaded — never a blocking read on
    # the LiveView process.
    socket = Overview.maybe_spawn(socket)

    # Physical path of the active VCT point — off-process, cached per
    # `{node, point}`, and a pure no-op when the selection has no point (an
    # unlinked project or an older remote node): nothing renders then.
    socket = PhysicalPath.maybe_spawn(socket)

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

    # Async GitHub-upstream detection (never runs synchronously — spawns a
    # supervised Task). Runs AFTER project restoration above so
    # `active_project_path`/`task_mode` are settled; no-ops when no project
    # is active, the mode is genesis_new, or a status is already present.
    # A VIRTUAL NODE (a workspace point) owns no checkout, so the GitHub seam
    # skips it inside `maybe_check/1`.
    socket = GitHub.maybe_check(socket)

    socket =
      if socket.assigns.workbench_open_requested, do: open_project_palette(socket), else: socket

    {:noreply, socket}
  end

  # --- Event dispatch ----------------------------------------------------
  #
  # The whole `handle_event/3` cluster lives in
  # `EvoDashWeb.ProjectsLive.Events`, which routes every event name to
  # `Events.Project` (project/palette, workspace editor, remote node, project
  # settings, path/directory pickers, `run_command`) or `Events.Task` (task
  # form/mode/quality/agent/model selection, the task launch, task management
  # and the GitHub issue flows). This module keeps ONE delegating clause so the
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
    # Gate guard (defense in depth): never open the palette while a selected
    # remote target is pending/failed — `@current_node` is still the LOCAL
    # BEAM node in that state, so project activation would touch local data
    # while the user believes they are operating on the remote node.
    if EvoDashWeb.RemoteGateComponents.gate_active?(socket.assigns) do
      socket
    else
      socket
      |> assign(:project_palette_open, true)
      |> assign(:palette_mode, :menu)
      |> assign(:palette_search, "")
      |> assign(:palette_selected_index, 0)
    end
  end

  # ---------------------------------------------------------------------------
  # Project overview surface (EvoDashWeb.ProjectsLive.Overview)
  # ---------------------------------------------------------------------------

  # True when the URL explicitly asks for the task composer: `wb_task=1`, a
  # resume id or a starting commit. Anything else with a selected project lands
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

  # The SYNCHRONOUS half of a selection change: re-activating the SAME value
  # (e.g. a repeated handle_params/3 run for one URL) is a no-op so the editor
  # drafts and the palette are never reset under the user.
  #
  # Public because `EvoDashWeb.ProjectsLive.Info`'s workspace-open continuation
  # and its auto-activation call it.
  def activate_selection(socket, value) when is_binary(value) do
    if value == "" or
         (socket.assigns[:active_project_path] == value and
            is_nil(socket.assigns[:task_resume_from])) do
      socket
    else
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

      ModelSelectionScope.pending_remote?(socket.assigns) ->
        socket

      EvoDashWeb.RemoteGateComponents.gate_active?(socket.assigns) ->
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
