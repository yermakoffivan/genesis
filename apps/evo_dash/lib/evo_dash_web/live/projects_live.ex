defmodule EvoDashWeb.ProjectsLive do
  @moduledoc """
  Project-based task dashboard for launching and monitoring EvoGit tasks.

  Users open a repository, and the dashboard auto-detects the task mode
  (genesis or evolve). Displays active tasks with live logs and inline
  project settings (the project's repository members).
  """
  use EvoDashWeb, :live_view
  alias EvoGit.TaskRegistry

  alias EvoDash.SafeCall

  alias EvoDashWeb.ProjectsLive.{
    StatePersistence,
    Project,
    Assigns,
    ProjectFlow,
    RemoteView,
    Attachments,
    GitHub,
    AsyncLoad,
    ModelSelectionScope,
    Notifications,
    TaskSubmit,
    Commands,
    Palette,
    Workspace,
    WorkspaceEdit,
    Overview,
    PhysicalPath,
    Info
  }

  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ThemeColor
  alias EvoDashWeb.LLMSelection
  alias EvoDash.NodeContext

  # Picker id for the objective editor's attach-file button — must match the
  # `data-picker-id` on the FilePicker hook button in
  # EvoDashWeb.TaskFormComponents.task_form/1 and the `@attach_picker_id`
  # literal in the AttachFile support module (kept as a literal in both
  # modules — a compile-time function call in a module attribute is fragile
  # under parallel compilation). The image/audio picker ids live in
  # EvoDashWeb.ProjectsLive.Info, which handles their picker results.
  @attach_picker_id "objective_file"

  # Speed ↔ quality segmented control values (STRING, mirrors :mode). The
  # default "balanced" is the untouched/absent case — see do_task_submit/4.
  @quality_levels ~w(fast balanced high_quality)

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

  # --- Project overview events (EvoDashWeb.ProjectsLive.Overview) ---

  # PRIMARY overview entry point: leave the overview for the task composer of
  # the SAME selection. `exec_path` is the value task admission takes — a
  # project's absolute OS path, or a workspace's POINT (the core rewrites it to
  # the workspace's physical directory) — never a substituted member path.
  # A selection with no execution path cannot compose anything, so the neutral
  # line asks for a project instead of patching the URL.
  @impl true
  def handle_event("compose_task", _params, socket) do
    case Overview.scope(socket.assigns).exec_path do
      path when is_binary(path) and path != "" ->
        {:noreply, push_patch(socket, to: overview_compose_url(socket, path))}

      _ ->
        {:noreply,
         put_flash(socket, :info, gettext("Nothing to run here — select a project first."))}
    end
  end

  # --- Workspace (= project) editor events -------------------------------
  #
  # ONE editor per project, rendered by
  # `EvoDashWeb.ProjectComponents.project_settings*` inside the composer's
  # Project Settings disclosure. Every MUTATION is OFF-PROCESS
  # (`WorkspaceEdit.*` → `NodeContext` → the core VCT, a registry write that
  # can hang or exit) and reports back as
  # `{{:workspace_saved, seq, node, point, action}, result}` — the `SafeCall`
  # tag travels NESTED. `workspace_saving` is the ONE in-flight marker: it
  # disables the controls and is cleared by every outcome (a spawn that cannot
  # start clears it here, since `SafeCall.start/4` sends nothing then).
  @impl true
  def handle_event(
        "workspace_details_input",
        %{"name" => name, "description" => description},
        socket
      ) do
    {:noreply,
     socket
     |> assign(:workspace_name_input, name)
     |> assign(:workspace_description_input, description)}
  end

  @impl true
  def handle_event("save_workspace_details", _params, socket) do
    point = workspace_point(socket)
    entry = Workspace.selected(socket.assigns)

    if is_binary(point) and not is_nil(entry) do
      node = socket.assigns[:current_node] || node()
      current = Workspace.display_name(entry, point)
      name = socket.assigns[:workspace_name_input] || current

      description =
        socket.assigns[:workspace_description_input] || text_of(Map.get(entry, :description))

      {:noreply,
       spawn_workspace_edit(socket, :details, fn ->
         WorkspaceEdit.save_details(node, point, name, description, current)
       end)}
    else
      {:noreply, put_flash(socket, :error, gettext("Select a project first."))}
    end
  end

  @impl true
  def handle_event("workspace_member_input", %{"member" => value}, socket),
    do: {:noreply, assign(socket, :workspace_member_input, value)}

  def handle_event("workspace_member_input", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("add_workspace_member", _params, socket) do
    point = workspace_point(socket)

    if is_binary(point) do
      node = socket.assigns[:current_node] || node()
      value = socket.assigns[:workspace_member_input] || ""

      {:noreply,
       spawn_workspace_edit(socket, :add_member, fn ->
         WorkspaceEdit.add_member(node, point, value)
       end)}
    else
      {:noreply, put_flash(socket, :error, gettext("Select a project first."))}
    end
  end

  @impl true
  def handle_event("remove_workspace_member", %{"member-id" => member_id}, socket)
      when is_binary(member_id) and member_id != "" do
    point = workspace_point(socket)

    if is_binary(point) do
      node = socket.assigns[:current_node] || node()

      {:noreply,
       spawn_workspace_edit(socket, :remove_member, fn ->
         WorkspaceEdit.remove_member(node, point, member_id)
       end)}
    else
      {:noreply, put_flash(socket, :error, gettext("Select a project first."))}
    end
  end

  def handle_event("remove_workspace_member", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event(
        "move_workspace_member",
        %{"member-id" => member_id, "direction" => direction},
        socket
      )
      when is_binary(member_id) and member_id != "" and direction in ["up", "down"] do
    point = workspace_point(socket)
    entry = Workspace.selected(socket.assigns)

    if is_binary(point) and not is_nil(entry) do
      node = socket.assigns[:current_node] || node()
      ids = Workspace.ordered_member_ids(entry)

      # A pure reorder (`{:ok, nil}` = nothing moved) still goes through the
      # one async path so the editor's in-flight marker behaves identically.
      {:noreply,
       spawn_workspace_edit(socket, :reorder, fn ->
         WorkspaceEdit.move_member(node, point, member_id, direction, ids)
       end)}
    else
      {:noreply, put_flash(socket, :error, gettext("Select a project first."))}
    end
  end

  def handle_event("move_workspace_member", _params, socket), do: {:noreply, socket}

  # --- Project Management Events ---

  @impl true
  def handle_event("open_project_palette", _params, socket) do
    {:noreply, open_project_palette(socket)}
  end

  @impl true
  def handle_event("close_project_palette", _params, socket) do
    {:noreply,
     socket
     |> assign(:project_palette_open, false)
     |> assign(:palette_mode, :menu)
     |> assign(:palette_search, "")
     |> assign(:palette_selected_index, 0)}
  end

  @impl true
  def handle_event("palette_search", %{"palette_search" => value}, socket) do
    {:noreply,
     socket
     |> assign(:palette_search, value)
     |> assign(:palette_selected_index, 0)}
  end

  @impl true
  def handle_event("palette_mode", %{"mode" => mode_str}, socket) do
    # Only the two path modes exist under the phase-2 model — the old
    # "New workspace" form is gone (Project Settings owns member editing), so
    # anything else falls back to the menu inside Palette.mode_atom/1.
    mode = Palette.mode_atom(mode_str)

    socket = assign(socket, :palette_mode, mode)

    # Seed path suggestions when entering open_path mode (node-aware: remote
    # suggestions resolve against the remote daemon's filesystem)
    socket =
      if mode == :open_path do
        assign(
          socket,
          :path_suggestions,
          Project.path_suggestions(
            socket.assigns.current_node,
            "",
            socket.assigns.projects
          )
        )
      else
        socket
      end

    {:noreply, socket}
  end

  # Opens ONE project (a workspace) — a `push_patch` whose `?project=` IS the
  # point; only a point already in the LOADED roster is accepted, see
  # EvoDashWeb.ProjectsLive.ProjectFlow.open_workspace/2.
  @impl true
  def handle_event("open_workspace", %{"point" => point}, socket) when is_binary(point),
    do: {:noreply, ProjectFlow.open_workspace(socket, point)}

  def handle_event("open_workspace", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("palette_keydown", %{"key" => key}, socket) do
    socket = Palette.handle_key(socket, key, socket.assigns.palette_mode)
    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_advanced", _params, socket) do
    {:noreply, assign(socket, :show_advanced, !socket.assigns.show_advanced)}
  end

  @impl true
  def handle_event("select_config_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, :config_tab, tab)}
  end

  @impl true
  def handle_event("create_project", params, socket) do
    ProjectFlow.create_project(socket, params)
  end

  @impl true
  def handle_event("open_project", params, socket) do
    ProjectFlow.open_project(socket, params)
  end

  @impl true
  def handle_event("select_project", params, socket) do
    ProjectFlow.select_project(socket, params)
  end

  # Forgets ("Forget project") ONE project — i.e. deletes its workspace LINK
  # from the VCT registry WITHOUT touching the member repositories or their own
  # links. Works in BOTH local and remote contexts (the call is node-aware).
  # ASYNC: the delete + the authoritative re-read run in one supervised task
  # (never in the LiveView process — a registry call can hang/exit); the row
  # disappears OPTIMISTICALLY on this render and the `{:projects_forgotten, seq,
  # node, result}` continuation assigns the authoritative list. A later
  # `{:vct_updated, node}` broadcast corrects a failed forget. The selected
  # index resets to 0 so keyboard navigation stays in sync with the shortened
  # list.
  @impl true
  def handle_event("forget_project", %{"point" => point}, socket) do
    node = socket.assigns[:current_node] || node()
    node_id = socket.assigns[:current_node_id]
    remote? = socket.assigns.remote? == true
    seq = socket.assigns.projects_seq + 1
    parent = self()

    socket =
      socket
      |> assign(:projects_seq, seq)
      |> assign(:palette_selected_index, 0)
      |> assign(
        :projects,
        Enum.reject(socket.assigns.projects, fn entry ->
          Map.get(entry, :point) == point
        end)
      )

    Task.Supervisor.start_child(EvoDash.TaskSupervisor, fn ->
      result =
        case SafeCall.run(fn -> NodeContext.delete_workspace(node, point) end) do
          {:ok, :ok} -> SafeCall.run(fn -> AsyncLoad.load_projects(remote?, node_id, node) end)
          {:ok, {:error, reason}} -> {:error, reason}
          {:error, reason} -> {:error, reason}
        end

      send(parent, {:projects_forgotten, seq, node, result})
    end)

    {:noreply, socket}
  end

  # --- Remote Node Events ---

  # Re-initiates a connection to the currently selected (failed/disconnected)
  # remote target. The connection is spawned on EvoDash.TaskSupervisor via the
  # shared NodeAware.initiate_remote_connect/2 helper — never blocks the
  # LiveView. Terminal outcomes arrive via "remote_connections" PubSub
  # broadcasts → handle_connection_status → push_patch once connected; only
  # synchronous errors are self-messaged back ({:remote_connect_result, ...}).
  @impl true
  def handle_event("retry_remote_connection", _params, socket) do
    if node_id = socket.assigns[:current_node_id] do
      EvoDashWeb.LiveHooks.NodeAware.initiate_remote_connect(socket, node_id)
    else
      socket
    end
    |> then(&{:noreply, &1})
  end

  # Switches back to the local node from a failed/disconnected remote context.
  # Reuses the existing {:node_selected, _} → NodeAware.handle_node_selected/2
  # path, which push_patches to the current path without the ?node= param.
  @impl true
  def handle_event("switch_to_local", _params, socket) do
    send(self(), {:node_selected, "local"})
    {:noreply, socket}
  end

  # --- Task Form Events ---

  @impl true
  def handle_event("task_change", %{"mode" => mode}, socket) do
    # A virtual node owns no repository, so a genesis mode (a crafted payload or
    # a stale client) settles on the evolve default instead of being selected.
    mode = TaskSubmit.settle_ui_mode(mode, socket.assigns.active_project_path)

    # Custom Agent mode requires a chosen agent (task_submit re-validates
    # it). When the user switches TO custom mode with no agent selected,
    # default to the first custom agent so the visible select always matches
    # what will be submitted (the form hides the "Auto (recommended)"
    # option in this mode).
    selected_agent_id = socket.assigns.selected_agent_id

    agent_id =
      if mode == "custom_agent" and
           not (is_binary(selected_agent_id) and String.trim(selected_agent_id) != "") do
        case socket.assigns.custom_agents do
          [first | _] -> Map.get(first, :id) || Map.get(first, "id")
          [] -> selected_agent_id
        end
      else
        selected_agent_id
      end

    socket =
      socket
      |> assign(:task_mode, mode)
      |> assign(:selected_agent_id, agent_id)

    {:noreply, StatePersistence.maybe_persist_state(socket)}
  end

  @impl true
  def handle_event("retry_model_selection", _params, socket) do
    if ModelSelectionScope.pending_remote?(socket.assigns) or
         EvoDashWeb.RemoteGateComponents.gate_active?(socket.assigns) do
      {:noreply, socket}
    else
      # Reuse the scoped loader; failures retain both the choice and pending
      # browser restore, and success alone restores launch readiness.
      {:noreply, AsyncLoad.maybe_spawn(socket, socket.assigns[:current_node_id])}
    end
  end

  @impl true
  def handle_event("select_provider_profile", %{"provider_profile_id" => id}, socket) do
    change_model_selection(socket, &LLMSelection.select_provider(&1, &2, id))
  end

  def handle_event("select_provider_profile", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("select_model", %{"model" => model}, socket) do
    change_model_selection(socket, &LLMSelection.select_model(&1, &2, model))
  end

  # Older open tabs send the former flat profile id. Validate explicit ids
  # strictly before migration; reconciliation alone would hide an invalid pin.
  # The empty-string sentinel still means explicit Auto.
  def handle_event("select_model", %{"model_id" => id}, socket) when is_binary(id) do
    change_model_selection(socket, fn bundle, _current ->
      with {:ok, opts} <- LLMSelection.task_opts(bundle, id) do
        {:ok, Keyword.get(opts, :model_spec, %{})}
      end
    end)
  end

  def handle_event("select_model", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("select_reasoning_effort", %{"reasoning_effort" => index}, socket) do
    change_model_selection(socket, &LLMSelection.select_reasoning_effort(&1, &2, index))
  end

  def handle_event("select_reasoning_effort", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("select_agent", %{"agent" => id}, socket) do
    {:noreply,
     socket
     |> assign(:selected_agent_id, id)
     |> StatePersistence.maybe_persist_state()}
  end

  # Speed ↔ quality segmented control. `level` is a STRING from the client
  # (phx-value-level) validated against a whitelist — never String.to_atom
  # (untrusted input, atom-table exhaustion). An unknown value is ignored so
  # the current selection stays.
  @impl true
  def handle_event("select_quality_level", %{"level" => level}, socket)
      when level in @quality_levels do
    {:noreply,
     socket
     |> assign(:quality_level, level)
     |> StatePersistence.maybe_persist_state()}
  end

  def handle_event("select_quality_level", _params, socket), do: {:noreply, socket}
  # Persist-agent-state toggle. The checkbox carries no
  # `name`/`form` association, so the assign is the single source of truth: a
  # click on a CHECKED checkbox sends `%{"value" => "true"}` while an
  # UNCHECKED click omits the `"value"` key entirely.
  @impl true
  def handle_event("toggle_persist_agent_state", params, socket) do
    {:noreply,
     socket
     |> assign(:persist_agent_state?, params["value"] == "true")
     |> StatePersistence.maybe_persist_state()}
  end

  # --- GitHub Issues Events ---
  #
  # Thin wrappers around EvoDashWeb.ProjectsLive.GitHub (all GitHub data
  # access is async via EvoDash.TaskSupervisor and node-aware via
  # EvoDash.NodeContext — the dashboard never calls gh/git directly).

  @impl true
  def handle_event("open_github_issues", _params, socket) do
    {:noreply, GitHub.open_modal(socket)}
  end

  @impl true
  def handle_event("close_github_modal", _params, socket) do
    {:noreply, GitHub.close_modal(socket)}
  end

  @impl true
  def handle_event("github_filter_state", %{"state" => state}, socket) do
    {:noreply, GitHub.filter_state(socket, state)}
  end

  @impl true
  def handle_event("github_fix_issue", %{"number" => number}, socket) do
    {:noreply, GitHub.fix_issue(socket, number)}
  end

  # Flash acknowledgement for the ClipboardCopy hook
  @impl true
  def handle_event("copied", _params, socket) do
    {:noreply, put_flash(socket, :info, gettext("Copied to clipboard"))}
  end

  @impl true
  def handle_event("tauri_detected", %{"tauri" => tauri}, socket) do
    {:noreply, assign(socket, :tauri_detected, tauri)}
  end

  @impl true
  def handle_event("platform_info", %{"platform" => platform}, socket) do
    {:noreply, assign(socket, :platform, platform)}
  end

  @impl true
  def handle_event("restore_state", params, socket) do
    requested_project = socket.assigns.workbench_reconnect_params["project"]
    same_node? = (params["node"] || "local") == (socket.assigns[:current_node_id] || "local")
    same_project? = is_nil(requested_project) or params["project"] in [nil, requested_project]

    if !same_node? or !same_project? do
      {:noreply, socket}
    else
      # Don't let restore_state overwrite a starting_commit that came from the URL
      # (set in handle_params from ?starting_commit=... query param)
      socket =
        if socket.assigns.task_starting_commit != "" do
          socket
        else
          StatePersistence.maybe_restore_assign(
            socket,
            :task_starting_commit,
            params["task_starting_commit"]
          )
        end

      # Don't let restore_state overwrite a resume_from that came from the URL
      # (set in handle_params from ?resume_from=... query param)
      socket =
        if socket.assigns.task_resume_from != "" do
          socket
        else
          StatePersistence.maybe_restore_assign(
            socket,
            :task_resume_from,
            params["task_resume_from"]
          )
        end

      socket =
        socket
        |> StatePersistence.maybe_restore_assign(:task_prompt, params["task_prompt"])
        |> StatePersistence.maybe_restore_show_project_settings(params["show_project_settings"])
        |> StatePersistence.maybe_restore_task_archive(params["task_archive"])
        |> StatePersistence.maybe_restore_persist_agent_state(params["persist_agent_state?"])
        |> StatePersistence.maybe_restore_show_advanced(params["show_advanced"])
        |> StatePersistence.maybe_restore_model_selection(params)
        |> StatePersistence.maybe_restore_assign(:selected_agent_id, params["selected_agent_id"])
        |> StatePersistence.maybe_restore_quality_level(params["quality_level"])

      # Always restore task_mode from sessionStorage — the user's explicit choice
      # takes precedence over auto-detection when returning to a project.
      # Normalizes a legacy persisted "reflect" value to "evolve_simple" (the
      # reflect mode was removed from the task form).
      socket =
        if git_task_draft?(socket.assigns.workbench_reconnect_params) do
          socket
        else
          StatePersistence.maybe_restore_task_mode(socket, params["task_mode"])
        end

      # A restored/legacy genesis mode can never select a genesis task for a
      # virtual node — settle on the evolve default the capsule offers.
      socket =
        assign(
          socket,
          :task_mode,
          TaskSubmit.settle_ui_mode(socket.assigns.task_mode, socket.assigns.active_project_path)
        )

      # The URL owns project activation, including while a remote load is pending.
      socket =
        if is_nil(requested_project) and is_nil(socket.assigns.active_project) do
          socket
          |> StatePersistence.maybe_restore_assign(:task_node_path, params["task_node_path"])
          |> then(fn socket ->
            case params["project"] do
              value when is_binary(value) and value != "" ->
                # The restored draft's project is a POINT (or a transient raw
                # path that resolves to one off-process) — the same selection
                # flow handle_params/3 runs, followed by a fresh picker/config
                # generation scoped to the restored project.
                socket
                |> activate_selection(value)
                |> maybe_request_open(value)
                |> AsyncLoad.maybe_spawn(socket.assigns[:current_node_id])

              _ ->
                socket
            end
          end)
        else
          socket
        end

      socket = maybe_restore_compose_task(socket)

      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("task_submit", %{"prompt" => prompt, "mode" => combined_mode} = params, socket) do
    path = socket.assigns.active_project_path
    selected_agent_id = socket.assigns.selected_agent_id

    cond do
      # A pending remote target still resolves current_node locally. Never
      # dispatch that remote form to the local registry, even for forged events.
      socket.assigns[:current_node_id] != nil and
          (socket.assigns.current_node == node() or
             EvoDashWeb.RemoteGateComponents.gate_active?(socket.assigns)) ->
        {:noreply,
         put_flash(socket, :error, gettext("Connect to the remote node before starting a task."))}

      # All task modes now require an active project (reflect mode was
      # removed) — keep the existing "No project selected" guard.
      is_nil(path) ->
        {:noreply,
         put_flash(socket, :error, gettext("No project selected. Please open a project first."))}

      # Custom Agent mode must run a user-defined custom agent as the root
      # agent (the cross-app contract requires the :agent opt) — nil/""/"Auto
      # (recommended)" can never launch a custom-mode task.
      combined_mode == "custom_agent" and
          not (is_binary(selected_agent_id) and String.trim(selected_agent_id) != "") ->
        # zh_CN: Custom Agent → "自定义智能体"（用户自定义的根智能体）
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Custom Agent mode requires selecting a custom agent.")
         )}

      true ->
        do_task_submit(prompt, combined_mode, params, socket)
    end
  end

  # --- Task Management Events ---
  #
  # Store mutations run through `EvoDash.SafeCall`: a `GenServer.call` to the
  # task store can time out (EXIT, not a rescue-able exception) or hit a dead
  # server. They stay SYNCHRONOUS because the user is looking at the row they
  # just acted on — only the reload/notification work is async.

  @impl true
  def handle_event("cancel_task", %{"task_id" => task_id}, socket) do
    case SafeCall.run(fn -> TaskRegistry.cancel_task(task_id) end) do
      {:ok, :ok} ->
        {:noreply,
         socket
         |> EvoDashWeb.LiveHooks.NodeAware.assign_active_tasks()
         |> assign(
           :notified_task_ids,
           MapSet.put(socket.assigns.notified_task_ids, task_id)
         )}

      {:ok, {:error, reason}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to cancel task: %{reason}", reason: inspect(reason))
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to cancel task: %{reason}", reason: inspect(reason))
         )}
    end
  end

  # Clearing the history is a store WRITE plus a full terminal-id re-scan — both
  # run in one supervised task. The notified set is marked NOT READY for the
  # duration so a `:node_aware_reload_tasks` landing mid-clear can never treat
  # the not-yet-cleared rows as new and notify for them; the continuation
  # (`{:task_history_cleared, seq, node, result}`) re-seeds it from the
  # post-clear scan and flips readiness back on.
  @impl true
  def handle_event("clear_task_history", _params, socket) do
    seq = socket.assigns.clear_history_seq + 1
    node = socket.assigns[:current_node] || node()
    parent = self()

    Task.Supervisor.start_child(EvoDash.TaskSupervisor, fn ->
      result =
        SafeCall.run(fn ->
          TaskRegistry.clear_finished_tasks()
          Notifications.load_terminal_ids()
        end)

      send(parent, {:task_history_cleared, seq, node, result})
    end)

    {:noreply,
     socket
     |> EvoDashWeb.LiveHooks.NodeAware.assign_active_tasks()
     |> assign(:notified_task_ids_ready?, false)
     |> assign(:clear_history_seq, seq)}
  end

  @impl true
  def handle_event("delete_task", %{"task_id" => task_id}, socket) do
    case SafeCall.run(fn -> TaskRegistry.delete_task(task_id) end) do
      {:ok, _} ->
        {:noreply,
         socket
         |> EvoDashWeb.LiveHooks.NodeAware.assign_active_tasks()
         |> assign(
           :notified_task_ids,
           MapSet.put(socket.assigns.notified_task_ids, task_id)
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to delete task: %{reason}", reason: inspect(reason))
         )}
    end
  end

  # --- Project Settings Events ---

  @impl true

  def handle_event("toggle_project_settings", _params, socket) do
    new_show = !socket.assigns.show_project_settings

    {:noreply,
     socket
     |> assign(:show_project_settings, new_show)
     # OPENING the panel always shows CURRENT settings: a fresh genesis.toml
     # read (and mtime) at this moment, so a hand-edited file is picked up
     # without waiting for the next task broadcast. Collapsing is a pure toggle.
     |> then(fn s -> if new_show, do: Project.refresh_config(s, true), else: s end)
     # Retain the legacy tab state for callers of this event.
     |> then(fn s ->
       if new_show, do: assign(s, :config_tab, "project_settings"), else: s
     end)
     |> StatePersistence.maybe_persist_state()}
  end

  # --- Path / Directory Picker Events ---
  @impl true
  def handle_event("path_input", %{"path" => value}, socket) do
    suggestions =
      Project.path_suggestions(
        socket.assigns.current_node,
        value,
        socket.assigns.projects
      )

    {:noreply, assign(socket, :path_suggestions, suggestions)}
  end

  @impl true
  def handle_event("new_project_path_input", %{"path" => value}, socket) do
    # The create-new-project palette form submits a single full project path
    # and is local-only (hidden in remote contexts), but suggestions resolve
    # node-aware like `path_input` for consistency with the shared
    # `@path_suggestions` assign.
    suggestions =
      Project.path_suggestions(
        socket.assigns.current_node,
        value,
        socket.assigns.projects
      )

    {:noreply, assign(socket, :path_suggestions, suggestions)}
  end

  @impl true

  def handle_event("directory_pick", %{"picker_id" => picker_id}, socket) do
    if socket.assigns.current_node == node() do
      # wx dialogs must only ever pop on the local node. The picker module is
      # resolved from the app env so there is no hard compile-time dependency
      # (the parallel DirectoryPicker work may not be compiled in this tree).
      module =
        Application.get_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker)

      if Code.ensure_loaded?(module) do
        case module.pick(self(), picker_id) do
          :ok ->
            # The dialog runs asynchronously; the result arrives later via
            # {:directory_picker_result, picker_id, result}. NEVER block the
            # LiveView on the modal dialog.
            {:noreply, socket}

          {:error, :unavailable} ->
            {:noreply, push_event(socket, "picker_result:#{picker_id}", %{unavailable: true})}
        end
      else
        {:noreply, push_event(socket, "picker_result:#{picker_id}", %{unavailable: true})}
      end
    else
      # Remote/headless node: never pop a wx dialog there; report unavailable.
      {:noreply, push_event(socket, "picker_result:#{picker_id}", %{unavailable: true})}
    end
  end

  @impl true
  def handle_event("file_pick", params, socket) do
    # Attach-file flow for the objective editor: same server-side picker as
    # "directory_pick" but in :file mode (the parallel DirectoryPicker work
    # adds pick/3 with a kind argument). The current DOM textarea value is
    # passed along and snapshotted as the base so the picked file's text can
    # be appended even if the user keeps typing while the dialog is open.
    #
    # Params are read defensively (Map.get) so this event tolerates the new
    # "kind" key carried by the image/audio attach buttons AND legacy callers
    # / tests that send only picker_id + prompt.
    picker_id = Map.get(params, "picker_id", @attach_picker_id)
    prompt = Map.get(params, "prompt", "")

    # The pick flow itself is kind-agnostic — the kind is implied by the
    # picker id when the directory_picker_result arrives (the text clause
    # starts a text read, image/audio a binary read; see the
    # directory_picker_result handlers below) — so the key is read only to
    # tolerate its presence.
    _kind = Map.get(params, "kind", "text")

    if socket.assigns.current_node == node() do
      # wx dialogs must only ever pop on the local node. The picker module is
      # resolved from the app env so there is no hard compile-time dependency.
      module =
        Application.get_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker)

      if Code.ensure_loaded?(module) do
        case module.pick(self(), picker_id, :file) do
          :ok ->
            # The dialog runs asynchronously; the result arrives later via
            # {:directory_picker_result, picker_id, result}. NEVER block the
            # LiveView on the modal dialog.
            bases = Map.put(socket.assigns.file_pick_bases, picker_id, prompt || "")
            {:noreply, assign(socket, :file_pick_bases, bases)}

          {:error, :unavailable} ->
            {:noreply, push_event(socket, "picker_result:#{picker_id}", %{unavailable: true})}
        end
      else
        {:noreply, push_event(socket, "picker_result:#{picker_id}", %{unavailable: true})}
      end
    else
      # Remote/headless node — never pop a dialog there.
      {:noreply, push_event(socket, "picker_result:#{picker_id}", %{unavailable: true})}
    end
  end

  @impl true
  def handle_event("file_pick_manual", params, socket) do
    # Manual path fallback for the attach-file "+" button: the FilePicker JS
    # hook reveals an inline path input when the native picker is unavailable
    # (headless server, remote node, picker disabled) and submits the typed
    # path here. The body — path validation, base-prompt snapshot and the
    # off-process read — lives in `EvoDashWeb.ProjectsLive.Attachments.manual/2`;
    # this clause head stays here so the page's event surface is unchanged.
    {:noreply, Attachments.manual(socket, params)}
  end

  @impl true
  def handle_event("remove_staged_attachment", %{"index" => index}, socket)
      when is_binary(index) do
    # Remove one staged binary attachment by list index (the chip's
    # phx-value-index). The index arrives as a string; parse it with a
    # rescue-free safe parse (never String.to_atom, never a bare raise) and
    # bounds-check against the current staged list. Invalid indices are a
    # no-op — the staged list only shrinks via valid removes.
    i =
      case Integer.parse(index) do
        {i, ""} when i >= 0 -> i
        _ -> nil
      end

    staged = socket.assigns.staged_attachments

    socket =
      if is_integer(i) and i < length(staged) do
        assign(socket, :staged_attachments, List.delete_at(staged, i))
      else
        socket
      end

    {:noreply, socket}
  end

  # Missing/non-string "index" payload → no-op (never raise on odd shapes).
  def handle_event("remove_staged_attachment", _params, socket) do
    {:noreply, socket}
  end

  # Project-config-defined shell commands can run for up to 30 s (see
  # Commands.run/2), so the System.cmd must NOT run in this process: it
  # would freeze every other event, render and heartbeat on the tab for the
  # whole command. The work moves into a supervised task under
  # EvoDash.TaskSupervisor and the outcome arrives as
  # `{{:command_result, seq, project_root, node, command}, result}` (doubly
  # nested: `EvoDash.SafeCall.start/3` sends `{tag, result}`). The monotonic
  # `:command_seq` is the stale-guard — only the newest run may touch the
  # assigns/flash.
  @impl true
  def handle_event("run_command", %{"command" => command}, socket) do
    commands = socket.assigns.commands
    project_root = socket.assigns.active_project_path
    node = socket.assigns[:current_node] || node()

    case Commands.lookup(commands, command) do
      nil ->
        {:noreply,
         put_flash(socket, :error, gettext("Command not found: %{command}", command: command))}

      cmd_string ->
        seq = socket.assigns.command_seq + 1

        case EvoDash.SafeCall.start(
               self(),
               {:command_result, seq, project_root, node, command},
               fn -> Commands.run(cmd_string, project_root) end
             ) do
          {:ok, _pid} ->
            {:noreply,
             socket
             |> assign(:command_seq, seq)
             |> assign(:command_running, command)
             |> put_flash(:info, gettext("Running '%{command}'…", command: command))}

          {:error, _reason} ->
            # The task never started, so no result will arrive: do NOT set the
            # running assign, and flash a retry-able error (the button still
            # works, nothing is left wedged).
            {:noreply,
             put_flash(
               socket,
               :error,
               gettext("Could not run '%{command}'. Please try again.", command: command)
             )}
        end
    end
  end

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

  defp present_param?(value), do: is_binary(value) and String.trim(value) != ""

  defp git_task_draft?(%{
         "wb_task" => "1",
         "wb_git_branch" => branch,
         "starting_commit" => commit
       })
       when is_binary(branch) and byte_size(branch) in 1..1024 and is_binary(commit),
       do: Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, commit)

  defp git_task_draft?(_), do: false

  # The overview's "New task" target: the composer for the overview's EXECUTION
  # path — the project path, or the workspace's OWN POINT (the core rewrites the
  # point to the workspace's physical directory; no member is substituted).
  # Built through `WorkbenchComponent.navigation_path/3` so a remote context
  # carries `&node=` (never `Helpers.with_node_param/2`, which appends `?` and
  # would corrupt the existing query). `wb_task=1` is load-bearing: it is what
  # `handle_params` reads back as `compose_task?`, so a browser reload or a deep
  # link of this URL lands in the composer instead of falling back to the
  # overview.
  defp overview_compose_url(socket, path) do
    EvoDashWeb.WorkbenchComponent.navigation_path(
      "/projects",
      socket.assigns[:current_node_id],
      project: path,
      wb_task: "1"
    )
  end

  # A returning user with a saved draft (or a resume that was restored from the
  # browser instead of the URL) lands in the COMPOSER, not on the overview:
  # existing draft state always skips the overview. It only ever SETS the flag
  # (never clears one the URL already set) and never touches the draft itself.
  defp maybe_restore_compose_task(socket) do
    assigns = socket.assigns

    if Map.get(assigns, :compose_task?) == true do
      socket
    else
      if present_param?(assigns[:task_prompt]) or present_param?(assigns[:task_resume_from]) do
        assign(socket, :compose_task?, true)
      else
        socket
      end
    end
  end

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

  # Picker transitions are pure and use only the already-loaded node bundle.
  # Invalid events leave the current selection intact; explicit choices discard
  # a pending browser restore so a delayed batch cannot resurrect it.
  defp change_model_selection(socket, transition) do
    case ModelSelectionScope.bundle(socket.assigns) do
      {:ok, bundle} ->
        case transition.(bundle, socket.assigns.selected_model_spec) do
          {:ok, spec} ->
            {:noreply,
             socket
             |> assign(:selected_model_spec, spec)
             |> assign(:pending_model_selection, nil)
             |> StatePersistence.maybe_persist_model_selection()}

          {:error, _reason} ->
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # do_task_submit/4 — builds the start_task opts and launches the task.
  # Called by handle_event("task_submit") AFTER its guards (project open +
  # custom mode has a selected agent). Lives down here with the other
  # private helpers so the handle_event/3 clauses stay grouped.
  #
  # The option building itself is PURE and lives in
  # EvoDashWeb.ProjectsLive.TaskSubmit: the UI combined-mode → core mode
  # mapping, the message/objective, build system, node path, starting commit,
  # archive, resume-from, the staged-attachment re-check and the
  # base64 `:attachments` opt, ending in the shared LaunchOptions
  # model/agent/quality/persistent-state policy. This function only wires it
  # up: the attachment-cap refusal, the async launch and the flashes.
  defp do_task_submit(prompt, combined_mode, params, socket) do
    path = socket.assigns.active_project_path
    {task_type, mode} = TaskSubmit.mode(combined_mode) |> TaskSubmit.settle(path)

    case TaskSubmit.build_opts(prompt, task_type, mode, path, params, socket.assigns) do
      {:ok, opts} ->
        # The launch itself is a store/RPC write (a `GenServer.call` locally,
        # an `:erpc` round-trip remotely) that can take seconds, so it runs in
        # a supervised task and the page stays responsive. The outcome arrives
        # as `{{:task_started, seq, task_type}, result}` where `result` keeps
        # `start_task`'s documented `{:ok, task} | {:error, reason}` shape:
        # `EvoDash.SafeCall.run/1` turns a dead, busy or timed-out target into
        # an ERROR VALUE instead of an EXIT that would take the page down, and
        # SafeCall.start/3 wraps it as `{tag, result}`.
        #
        # The prompt, the staged attachments and the form are deliberately NOT
        # cleared here: the ack owns that, so a launch that fails still leaves
        # a retry-able form (a "Failed to start task" flash must never arrive
        # with an emptied textarea).
        remote? = socket.assigns.remote?
        current_node = socket.assigns.current_node
        seq = socket.assigns.task_launch_seq + 1

        case SafeCall.start(self(), {:task_started, seq, task_type}, fn ->
               SafeCall.run(fn ->
                 if remote? do
                   NodeContext.start_task(current_node, task_type, opts)
                 else
                   TaskRegistry.start_task(task_type, opts)
                 end
               end)
               |> case do
                 {:ok, start_result} -> start_result
                 {:error, reason} -> {:error, reason}
               end
             end) do
          {:ok, _pid} ->
            {:noreply,
             socket
             |> assign(:task_launch_seq, seq)
             |> assign(:task_launching, true)}

          {:error, reason} ->
            # The task never started, so no ack will arrive: clear the marker
            # and report the failure exactly like a refused launch.
            {:noreply,
             socket
             |> assign(:task_launching, false)
             |> put_flash(
               :error,
               gettext("Failed to start task: %{reason}", reason: inspect(reason))
             )}
        end

      # The staged attachments are deliberately left in place (nothing is
      # cleared) so the user can trim them and retry.
      # zh_CN: 附件超过数量/大小上限，任务未启动，已暂存的附件保留，用户可删除后重试。
      {:error, :attachments_over_cap} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "Too many attachments or an attachment is too large — remove some and try again."
           )
         )}

      # No model configured: the pre-spawn guard refuses the launch, so no ack
      # will ever arrive. Render the SAME friendly, actionable line the async
      # ack uses for `:no_task_model`, so both routes agree byte-for-byte
      # instead of falling into the generic "Failed to start task" wording.
      # zh_CN: 服务器尚未配置模型，任务未启动，提示用户先去配置模型。
      {:error, :no_task_model} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Configure a model on this server before launching a task.")
         )}

      # Same line as the async ack's clause: a workspace whose links no longer
      # resolve cannot run, so the user is asked to relink it or open a member.
      # zh_CN: 工作区链接已失效（成员全部无法解析），任务未启动，提示用户重新链接或打开成员项目。
      {:error, :vct_link_unresolvable} ->
        {:noreply, put_flash(socket, :error, Workspace.error_message(:vct_link_unresolvable))}

      # Same refusal, pre-spawn: nothing is started, so no ack will arrive.
      # zh_CN: 项目还没有已解析的仓库，任务未启动，提示去项目设置添加仓库。
      {:error, :no_resolved_members} ->
        {:noreply,
         put_flash(socket, :error, Workspace.launch_error_message(:no_resolved_members))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to start task: %{reason}", reason: inspect(reason))
         )}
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
  defp maybe_request_open(socket, value) do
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

  # The selected workspace's POINT (nil when the selection is a bare project).
  defp workspace_point(socket) do
    case socket.assigns[:active_project_path] do
      path when is_binary(path) ->
        case socket.assigns[:active_project] do
          %{point: point} when is_binary(point) and point != "" ->
            point

          _ ->
            if DraftScope.workspace_point?(path), do: path, else: nil
        end

      _ ->
        nil
    end
  end

  defp text_of(value) when is_binary(value), do: value
  defp text_of(_value), do: ""

  # ONE off-process member/details mutation: bump the generation, mark the
  # editor busy, and ALWAYS clear both again (a failed spawn sends nothing, so
  # the spawning arm clears its own marker).
  defp spawn_workspace_edit(socket, action, fun) do
    seq = (socket.assigns[:workspace_save_seq] || 0) + 1
    point = workspace_point(socket)
    node = socket.assigns[:current_node] || node()

    socket =
      socket
      |> assign(:workspace_save_seq, seq)
      |> assign(:workspace_saving, action)

    case EvoDash.SafeCall.start(
           self(),
           {:workspace_saved, seq, node, point, action},
           fun,
           supervisor: EvoDash.TaskSupervisor
         ) do
      {:ok, _pid} ->
        socket

      {:error, _reason} ->
        socket
        |> assign(:workspace_saving, nil)
        |> put_flash(:error, gettext("Could not save the project. Try again."))
    end
  end
end
