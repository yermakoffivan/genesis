defmodule EvoDashWeb.ProjectsLive.Events.Project do
  @moduledoc """
  Project, palette, workspace-editor, remote-node, project-settings and
  path-picker events of `EvoDashWeb.ProjectsLive`.
  Every `handle/3` clause below was moved VERBATIM out of the page module's
  `handle_event/3` cluster — same guards, same assigns, same `{:noreply, …}`
  returns, same flashes and same gettext strings — and is dispatched by name
  from `EvoDashWeb.ProjectsLive.Events.handle/3`, which the page reaches
  through its ONE delegating `handle_event/3` clause.
  `handle/3` is this module's own entry point, not a LiveView callback, so the
  clauses carry no `@impl`.
  """
  use Gettext, backend: EvoDashWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3, push_event: 3]

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall

  alias EvoDashWeb.ProjectsLive.{
    AsyncLoad,
    Attachments,
    Commands,
    Palette,
    Project,
    ProjectFlow,
    StatePersistence,
    TaskSubmit,
    Workspace,
    WorkspaceEdit
  }

  alias EvoDashWeb.DraftScope

  # The page module, for the helpers that stay page-side: `activate_selection/2`
  # and `maybe_request_open/2` are ALSO used by the page's `handle_params/3`,
  # and `open_project_palette/1`, `present_param?/1` + `git_task_draft?/1` by
  # `handle_params/3` and `EvoDashWeb.ProjectsLive.Info`.
  alias EvoDashWeb.ProjectsLive

  # Picker id for the objective editor's attach-file button — must match the
  # `data-picker-id` on the FilePicker hook button in
  # EvoDashWeb.TaskFormComponents.task_form/1 and the `@attach_picker_id`
  # literal in the AttachFile support module (kept as a literal in both
  # modules — a compile-time function call in a module attribute is fragile
  # under parallel compilation). The image/audio picker ids live in
  # EvoDashWeb.ProjectsLive.Info, which handles their picker results.
  @attach_picker_id "objective_file"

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
  def handle(
        "workspace_details_input",
        %{"name" => name, "description" => description},
        socket
      ) do
    {:noreply,
     socket
     |> assign(:workspace_name_input, name)
     |> assign(:workspace_description_input, description)}
  end

  def handle("save_workspace_details", _params, socket) do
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

  def handle("workspace_member_input", %{"member" => value}, socket),
    do: {:noreply, assign(socket, :workspace_member_input, value)}

  def handle("workspace_member_input", _params, socket), do: {:noreply, socket}

  def handle("add_workspace_member", _params, socket) do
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

  def handle("remove_workspace_member", %{"member-id" => member_id}, socket)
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

  def handle("remove_workspace_member", _params, socket), do: {:noreply, socket}

  def handle(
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

  def handle("move_workspace_member", _params, socket), do: {:noreply, socket}

  # --- Project Management Events ---

  def handle("open_project_palette", _params, socket) do
    {:noreply, ProjectsLive.open_project_palette(socket)}
  end

  def handle("close_project_palette", _params, socket) do
    {:noreply,
     socket
     |> assign(:project_palette_open, false)
     |> assign(:palette_mode, :menu)
     |> assign(:palette_search, "")
     |> assign(:palette_selected_index, 0)}
  end

  def handle("palette_search", %{"palette_search" => value}, socket) do
    {:noreply,
     socket
     |> assign(:palette_search, value)
     |> assign(:palette_selected_index, 0)}
  end

  def handle("palette_mode", %{"mode" => mode_str}, socket) do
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
  def handle("open_workspace", %{"point" => point}, socket) when is_binary(point),
    do: {:noreply, ProjectFlow.open_workspace(socket, point)}

  def handle("open_workspace", _params, socket), do: {:noreply, socket}

  def handle("palette_keydown", %{"key" => key}, socket) do
    socket = Palette.handle_key(socket, key, socket.assigns.palette_mode)
    {:noreply, socket}
  end

  def handle("toggle_advanced", _params, socket) do
    {:noreply, assign(socket, :show_advanced, !socket.assigns.show_advanced)}
  end

  def handle("select_config_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, :config_tab, tab)}
  end

  # `ProjectFlow.*` entry points return a BARE socket (they are used inside
  # socket pipelines — `Palette.handle_key/3`, `open_workspace/2`,
  # `create_project/2`'s own `request_open/3` chain), while every `handle/3`
  # clause in this module is dispatched from the page's ONE delegating
  # `handle_event/3` and MUST return the LiveView `{:noreply, socket}` tuple.
  def handle("create_project", params, socket) do
    {:noreply, ProjectFlow.create_project(socket, params)}
  end

  def handle("open_project", params, socket) do
    {:noreply, ProjectFlow.open_project(socket, params)}
  end

  def handle("select_project", params, socket) do
    {:noreply, ProjectFlow.select_project(socket, params)}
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
  def handle("forget_project", %{"point" => point}, socket) do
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
  def handle("retry_remote_connection", _params, socket) do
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
  def handle("switch_to_local", _params, socket) do
    send(self(), {:node_selected, "local"})
    {:noreply, socket}
  end

  # Flash acknowledgement for the ClipboardCopy hook
  def handle("copied", _params, socket) do
    {:noreply, put_flash(socket, :info, gettext("Copied to clipboard"))}
  end

  def handle("tauri_detected", %{"tauri" => tauri}, socket) do
    {:noreply, assign(socket, :tauri_detected, tauri)}
  end

  def handle("platform_info", %{"platform" => platform}, socket) do
    {:noreply, assign(socket, :platform, platform)}
  end

  def handle("restore_state", params, socket) do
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
        if ProjectsLive.git_task_draft?(socket.assigns.workbench_reconnect_params) do
          socket
        else
          StatePersistence.maybe_restore_task_mode(socket, params["task_mode"])
        end

      # A restored genesis mode survives only when the selected workspace entry
      # resolves a primary member path (the core routes genesis to it); a
      # workspace without one settles on the evolve default the capsule offers.
      socket =
        assign(
          socket,
          :task_mode,
          TaskSubmit.settle_ui_mode(
            socket.assigns.task_mode,
            socket.assigns.active_project_path,
            Workspace.selected(socket.assigns)
          )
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
                |> ProjectsLive.activate_selection(value)
                |> ProjectsLive.maybe_request_open(value)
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

  # --- Project Settings Events ---

  def handle("toggle_project_settings", _params, socket) do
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
  def handle("path_input", %{"path" => value}, socket) do
    suggestions =
      Project.path_suggestions(
        socket.assigns.current_node,
        value,
        socket.assigns.projects
      )

    {:noreply, assign(socket, :path_suggestions, suggestions)}
  end

  def handle("new_project_path_input", %{"path" => value}, socket) do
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

  def handle("directory_pick", %{"picker_id" => picker_id}, socket) do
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

  def handle("file_pick", params, socket) do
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

  def handle("file_pick_manual", params, socket) do
    # Manual path fallback for the attach-file "+" button: the FilePicker JS
    # hook reveals an inline path input when the native picker is unavailable
    # (headless server, remote node, picker disabled) and submits the typed
    # path here. The body — path validation, base-prompt snapshot and the
    # off-process read — lives in `EvoDashWeb.ProjectsLive.Attachments.manual/2`;
    # this clause head stays here so the page's event surface is unchanged.
    {:noreply, Attachments.manual(socket, params)}
  end

  def handle("remove_staged_attachment", %{"index" => index}, socket)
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
  def handle("remove_staged_attachment", _params, socket) do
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
  def handle("run_command", %{"command" => command}, socket) do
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

  # ---------------------------------------------------------------------------
  # Workspace editor / restore continuations (only the clauses above use them)
  # ---------------------------------------------------------------------------
  # A returning user with a saved draft (or a resume that was restored from the
  # browser instead of the URL) lands in the COMPOSER, not on the overview:
  # existing draft state always skips the overview. It only ever SETS the flag
  # (never clears one the URL already set) and never touches the draft itself.
  defp maybe_restore_compose_task(socket) do
    assigns = socket.assigns

    if Map.get(assigns, :compose_task?) == true do
      socket
    else
      if ProjectsLive.present_param?(assigns[:task_prompt]) or
           ProjectsLive.present_param?(assigns[:task_resume_from]) do
        assign(socket, :compose_task?, true)
      else
        socket
      end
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
