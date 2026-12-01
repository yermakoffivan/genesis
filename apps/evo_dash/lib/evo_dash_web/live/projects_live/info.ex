defmodule EvoDashWeb.ProjectsLive.Info do
  @moduledoc """
  The `handle_info/2` cluster of `EvoDashWeb.ProjectsLive`.

  Every PubSub broadcast and async-result continuation the Projects page
  consumes lives here with the exact clause heads the page used to define, and
  the clauses keep returning `{:noreply, socket}` while touching only the
  assigns the page owns. `EvoDashWeb.ProjectsLive` keeps ONE catch-all that
  delegates to `handle/2`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  import Phoenix.LiveView

  import EvoDashWeb.Helpers, only: [config_status: 0, format_remote_reason: 1]

  use Gettext, backend: EvoDashWeb.Gettext

  alias EvoDash.SafeCall

  alias EvoDashWeb.ProjectsLive.{
    Assigns,
    AsyncLoad,
    Attachments,
    Commands,
    GitHub,
    ModelSelectionScope,
    Notifications,
    Overview,
    PhysicalPath,
    Project,
    StatePersistence,
    Workspace
  }

  # The page module, for the helpers that stay private-page-side (project
  # activation and the git task mode are ALSO used by `handle_event/3` and
  # `handle_params/3`).
  alias EvoDashWeb.ProjectsLive

  # Attach-file picker ids — the literal counterparts of the picker ids in
  # EvoDashWeb.ProjectsLive.Attachments (whose reads push their result on the
  # same id's channel) and of the `data-picker-id` buttons in
  # EvoDashWeb.TaskFormComponents.task_form/1, kept as literals in each module
  # under parallel compilation.
  @attach_picker_id "objective_file"
  @attach_picker_id_image "objective_file_image"
  @attach_picker_id_audio "objective_file_audio"

  def handle({:directory_picker_result, @attach_picker_id, {:ok, path}}, socket) do
    {:noreply, Attachments.start_pick(socket, @attach_picker_id, path)}
  end

  # Image/audio picker results route to the binary staging flow. These picker
  # ids are the literal counterparts of the @attach_picker_id_image /
  # @attach_picker_id_audio attrs in the Attachments support module (which push
  # the result on the same id's channel), kept as literals in both modules
  # under parallel compilation.
  def handle({:directory_picker_result, @attach_picker_id_image, {:ok, path}}, socket) do
    {:noreply, Attachments.start_pick(socket, @attach_picker_id_image, path)}
  end

  def handle({:directory_picker_result, @attach_picker_id_audio, {:ok, path}}, socket) do
    {:noreply, Attachments.start_pick(socket, @attach_picker_id_audio, path)}
  end

  # The ONE result message of an off-process attachment read: a plain send/2
  # from the supervised task (EvoDashWeb.ProjectsLive.AttachFile), hence the
  # doubly nested tag. `Attachments.loaded/5` owns the `:attach_pending` guard
  # (a result whose pick is no longer pending — superseded, or discarded by a
  # node switch — is dropped) and applies the base prompt snapshotted when
  # that pick started.
  def handle({{:attachment_loaded, picker_id, path, kind}, result}, socket) do
    {:noreply, Attachments.loaded(socket, picker_id, path, kind, result)}
  end

  def handle({:directory_picker_result, picker_id, {:ok, path}}, socket) do
    {:noreply, push_event(socket, "picker_result:#{picker_id}", %{path: path})}
  end

  def handle({:directory_picker_result, picker_id, :cancelled}, socket) do
    {:noreply, push_event(socket, "picker_result:#{picker_id}", %{cancelled: true})}
  end

  def handle({:directory_picker_result, picker_id, :unavailable}, socket) do
    {:noreply, push_event(socket, "picker_result:#{picker_id}", %{unavailable: true})}
  end

  def handle({:node_selected, node_id}, socket) do
    EvoDashWeb.LiveHooks.NodeAware.handle_node_selected(socket, node_id)
  end

  def handle({:remote_connection_status, _, _} = msg, socket) do
    EvoDashWeb.LiveHooks.NodeAware.handle_connection_status(socket, msg)
  end

  # Sync-error fallback for NodeAware.initiate_remote_connect/2: the subsystem
  # is unavailable / the target is unknown / the manager failed to start — NO
  # "remote_connections" broadcast ever arrives on these arms, so the gate can
  # never reconcile; the flash is the surfacing mechanism. Terminal outcomes
  # arrive only via PubSub broadcasts handled by NodeAware.handle_connection_status/2.
  def handle({:remote_connect_result, _target_id, {:error, reason}}, socket) do
    message =
      case reason do
        :remote_connection_unavailable ->
          gettext("Remote connect unavailable — the remote connection subsystem is not running.")

        _ ->
          gettext("Remote connect failed: %{reason}", reason: format_remote_reason(reason))
      end

    {:noreply, put_flash(socket, :error, message)}
  end

  def handle({:task_updated, _task_id, _status, _node} = msg, socket) do
    # Node-identity task broadcast — node-filtered (foreign-node events are
    # dropped BEFORE the debounce is scheduled) and debounced (300ms trailing
    # edge) inside NodeAware.handle_task_info/2, which already returns
    # {:noreply, socket}.
    EvoDashWeb.LiveHooks.NodeAware.handle_task_info(socket, msg)
  end

  def handle({:task_deleted, _task_id, _node} = msg, socket) do
    EvoDashWeb.LiveHooks.NodeAware.handle_task_info(socket, msg)
  end

  # Debounced reload fired by NodeAware after task broadcasts: refreshes the
  # sidebar, reloads project settings when the settings panel is open, and
  # spawns the browser-notification scan for newly finished tasks.
  #
  # NOTHING here blocks on the store: the notification scan runs in a
  # supervised task (Notifications.spawn_scan/4 — terminal-id projection + one
  # full-row read per NEWLY terminal id) and its outcome arrives as
  # `{:task_notifications, seq, node, result}`. The scan is skipped entirely
  # until the notified-id set has been SEEDED (`notified_task_ids_ready?`) —
  # diffing against an unseeded empty set would notify for every historical
  # task. Notifications are LOCAL-context only.
  #
  # Node-aware: the sidebar reload goes through
  # NodeAware.load_running_and_pending_tasks/1 (remote tasks via RPC, empty
  # lists in pending/error remote contexts).
  def handle(:node_aware_reload_tasks, socket) do
    # Refresh project settings if shown — but only when genesis.toml actually
    # changed on disk. This debounce fires on the trailing edge of EVERY task
    # broadcast (continuously while a task runs), so re-parsing TOML here would
    # be pure churn: the task debounce alone never reloads unchanged settings.
    # The workspace member roster is owned by the VCT reload, never re-read here.
    socket =
      if Map.get(socket.assigns, :show_project_settings, false) and
           Map.get(socket.assigns, :active_project_path) do
        Project.refresh_config(socket)
      else
        socket
      end

    socket =
      if socket.assigns[:current_node_id] == nil and
           socket.assigns.notified_task_ids_ready? == true do
        seq = socket.assigns.task_notifications_seq + 1

        Notifications.spawn_scan(
          self(),
          seq,
          socket.assigns[:current_node] || node(),
          socket.assigns.notified_task_ids
        )

        assign(socket, :task_notifications_seq, seq)
      else
        socket
      end

    socket = EvoDashWeb.LiveHooks.NodeAware.load_running_and_pending_tasks(socket)

    {:noreply, EvoDashWeb.LiveHooks.NodeAware.clear_task_reload_pending(socket)}
  end

  # Continuation of the notification scan started above. Stale-guarded on the
  # captured seq (a newer scan superseded this one), the node (a node switch
  # happened) and the node context (notifications are local-only). An error
  # result leaves the state untouched — the next debounced reload retries.
  def handle({:task_notifications, seq, node, result}, socket) do
    if seq != socket.assigns.task_notifications_seq or
         node != (socket.assigns[:current_node] || node()) or
         socket.assigns[:current_node_id] != nil do
      {:noreply, socket}
    else
      case result do
        {:ok, {new_ids, notifications}} ->
          socket =
            assign(
              socket,
              :notified_task_ids,
              MapSet.union(socket.assigns.notified_task_ids, MapSet.new(new_ids))
            )

          socket =
            Enum.reduce(notifications, socket, fn {_id, title, body}, sock ->
              push_event(sock, "task_notification", %{title: title, body: body})
            end)

          {:noreply, socket}

        {:error, _reason} ->
          {:noreply, socket}
      end
    end
  end

  # Continuation of the ASYNC clear-history batch (see the
  # `clear_task_history` event): re-seeds the notified-id set from the
  # post-clear scan and flips readiness back on. `ids` is nil when the
  # post-clear scan itself failed — the already-notified ids are kept and
  # readiness is restored so detection resumes.
  def handle({:task_history_cleared, seq, node, result}, socket) do
    if seq != socket.assigns.clear_history_seq or
         node != (socket.assigns[:current_node] || node()) do
      {:noreply, socket}
    else
      case result do
        {:ok, ids} ->
          {:noreply,
           socket
           |> assign(
             :notified_task_ids,
             MapSet.union(socket.assigns.notified_task_ids, ids || MapSet.new())
           )
           |> assign(:notified_task_ids_ready?, true)}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:notified_task_ids_ready?, true)
           |> put_flash(
             :error,
             gettext("Failed to clear task history: %{reason}", reason: inspect(reason))
           )}
      end
    end
  end

  # Continuation of the ASYNC VCT project-list reload (the `{:vct_updated,
  # node}` PubSub broadcast). Stale-guarded on the seq, the node and the node
  # context; an error leaves the current list alone.
  def handle({:projects_loaded, seq, node_id, node, result}, socket) do
    if seq != socket.assigns.projects_seq or
         node_id != socket.assigns[:current_node_id] or
         node != (socket.assigns[:current_node] || node()) do
      {:noreply, socket}
    else
      case result do
        {:ok, projects} ->
          # The VCT registry is the point source for a URL-activated project
          # whose activation ran before this list landed — re-run the physical
          # path lookup now that the point is known (still one read per key).
          # The AUTHORITATIVE roster also carries a renamed workspace's new
          # display name, which `:active_project` derived once at activation:
          # refresh it so the palette trigger row and the workbench tab title
          # agree with the roster after every reload.
          {:noreply,
           socket
           |> assign(:projects, projects)
           |> PhysicalPath.maybe_spawn()
           |> refresh_active_project_name_from(projects)}

        {:error, _reason} ->
          {:noreply, socket}
      end
    end
  end

  # Continuation of the ASYNC optimistic project forget (see the
  # `forget_project` event). The optimistic list already dropped the row;
  # success replaces it with the authoritative filtered list, an error reloads
  # the authoritative list and flashes.
  def handle({:projects_forgotten, seq, node, result}, socket) do
    if seq != socket.assigns.projects_seq or
         node != (socket.assigns[:current_node] || node()) do
      {:noreply, socket}
    else
      case result do
        {:ok, projects} ->
          {:noreply, assign(socket, :projects, AsyncLoad.filter_absolute_projects(projects))}

        {:error, reason} ->
          socket =
            case SafeCall.run(fn ->
                   AsyncLoad.load_projects(
                     socket.assigns.remote? == true,
                     socket.assigns[:current_node_id],
                     node
                   )
                 end) do
              {:ok, projects} ->
                assign(socket, :projects, AsyncLoad.filter_absolute_projects(projects))

              {:error, _reason} ->
                socket
            end

          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Failed to forget project: %{reason}", reason: inspect(reason))
           )}
      end
    end
  end

  # The VCT project + WORKSPACE lists are reloaded in a supervised task — the
  # registry/RPC read must never run in the LiveView process. A pending/error
  # remote context never consumes the reload (its own activation owns the list).
  def handle({:vct_updated, node}, socket) do
    send_update(EvoDashWeb.WorkbenchComponent, id: "workbench-projects", refresh: true)

    pending_remote? =
      is_binary(socket.assigns[:current_node_id]) and socket.assigns[:current_node] == node()

    if node != (socket.assigns[:current_node] || node()) or pending_remote? do
      {:noreply, socket}
    else
      send_update(EvoDashWeb.WorkbenchTopBar, id: "workbench-top-actions", refresh: true)
      {:noreply, reload_vct(socket)}
    end
  end

  # A config change on THIS page's node AND in THIS page's own config dir
  # invalidates the canonical picker bundle: the core broadcasts
  # `{:config_reloaded, node, dir, generation}` once per content-fingerprint
  # change on the `"config"` topic, so a Settings save (or any other writer)
  # refreshes the provider/model inventory instead of leaving the task form in
  # its "Loading models…" state until a remount.
  # DIR OWNERSHIP: a broadcast is consumed only when `dir` is the page's OWN
  # config dir — `EvoGit.Config.config_dir/0`, resolved here in the page's
  # process so it walks the page's spawn chain. A foreign dir belongs to another
  # instance: it can neither invalidate this page's bundle nor change this
  # node's config status, so it skips BOTH the batch spawn and the
  # `:load_config_status` self-send. Production runs exactly ONE config dir, so
  # the condition is a no-op there; on a host running several (isolated test
  # dirs, a future multi-instance host) it stops a foreign broadcast from
  # clearing the picker's ready state.
  # A remote target's config never arrives here (the broadcast comes from the
  # publishing BEAM), and the connection gate owns the pending/connecting UX —
  # a batch spawned then would be dropped by the pending guard.
  def handle({:config_reloaded, node, dir, generation}, socket) do
    node_matches? = node == (socket.assigns[:current_node] || node())
    own_config_dir? = dir == EvoGit.Config.config_dir()

    if node_matches? and own_config_dir? and
         not ModelSelectionScope.pending_remote?(socket.assigns) and
         not EvoDashWeb.RemoteGateComponents.gate_active?(socket.assigns) do
      if stale_config_generation?(socket.assigns[:config_generation], dir, generation) do
        {:noreply, socket}
      else
        # The handled generation is stored only when a batch is ACTUALLY
        # spawned, so repeated broadcasts cannot pile up loads.
        socket =
          socket
          |> assign(:config_generation, {dir, generation})
          |> AsyncLoad.maybe_spawn(socket.assigns[:current_node_id])

        # Refresh the layout's config-warning banner from the same event.
        send(self(), :load_config_status)

        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle(:load_config_status, socket) do
    # Read the cached local status after first paint; no TOML parsing on this path.
    {:noreply, assign(socket, :config_status, config_status())}
  end

  # Continuation of the ASYNC project command run (see the "run_command" event
  # clause). Stale-guarded on the monotonic `:command_seq`, the project root the
  # command was started for, and the node: a superseding run, a project switch
  # or a node switch drops the result (the task's own output never lands on a
  # different project/view).
  def handle({{:command_result, seq, project_root, node, command}, result}, socket) do
    if seq != socket.assigns.command_seq or
         project_root != socket.assigns.active_project_path or
         node != (socket.assigns[:current_node] || node()) do
      {:noreply, socket}
    else
      socket = assign(socket, :command_running, nil)

      case result do
        {:ok, {:ok, output, 0}} ->
          {:noreply,
           put_flash(
             socket,
             :info,
             gettext("Command '%{command}' completed:\n%{output}",
               command: command,
               output: Commands.truncate_output(output)
             )
           )}

        {:ok, {:ok, output, exit_code}} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Command '%{command}' failed (exit %{code}):\n%{output}",
               command: command,
               code: exit_code,
               output: Commands.truncate_output(output)
             )
           )}

        {:ok, {:error, error}} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Error running '%{command}': %{error}",
               command: command,
               error: to_string(error)
             )
           )}

        # The guarded call itself exited/raised inside the task (the OS work is
        # already rescued in Commands.run/2, so this is the SafeCall
        # boundary): report it as the same user-facing error.
        {:error, reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Error running '%{command}': %{error}",
               command: command,
               error: inspect(reason)
             )
           )}
      end
    end
  end

  # Continuation of the ASYNC task launch (see do_task_submit/4): the start
  # call runs in a supervised task, so THIS is where the prompt, the staged
  # attachments and the printed form are finally cleared — never before the
  # ack, which is what keeps a failed launch retry-able. Stale-guarded on the
  # monotonic `:task_launch_seq`: a superseded launch's result must never clear
  # the form of a newer submission.
  #
  # The message is DOUBLY nested — `EvoDash.SafeCall.start/3` sends
  # `{tag, result}` for the tag `{:task_started, seq, task_type}` — so `result`
  # is the SafeCall envelope: `{:ok, {:ok, task}}` on success,
  # `{:ok, {:error, reason}}` for a refused start, and a bare `{:error, reason}`
  # when the guarded call itself exited/raised inside the task.
  def handle({{:task_started, seq, task_type}, result}, socket) do
    if seq != socket.assigns.task_launch_seq do
      {:noreply, socket}
    else
      socket = assign(socket, :task_launching, false)

      case result do
        {:ok, {:ok, task}} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             gettext("%{type} task started with ID: %{id}",
               type: String.capitalize(to_string(task_type)),
               id: task.id
             )
           )
           |> EvoDashWeb.LiveHooks.NodeAware.assign_active_tasks()
           # The prompt is intentionally cleared after a successful launch.
           # assign_form_defaults/1 resets @task_prompt to "" (so the server
           # re-seeds data-layout="compact"), and the "clear_prompt" push_event
           # empties the visible textarea — which morphdom skips under
           # phx-update="ignore" — and removes the persisted draft, so neither
           # the DOM nor a reload can resurrect the submitted prompt.
           |> Assigns.assign_form_defaults()
           # Staged binary attachments must survive mode changes but NOT a
           # successful launch — cleared here (after assign_form_defaults,
           # which keeps a fixed key list and has no knowledge of staging)
           # rather than inside assign_form_defaults/1.
           |> assign(:staged_attachments, [])
           |> StatePersistence.maybe_persist_state()
           |> push_event("clear_prompt", %{})}

        {:ok, {:error, :no_task_model}} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Configure a model on this server before launching a task.")
           )}

        # zh_CN: 工作区链接已失效（成员全部无法解析），任务未启动，提示用户重新链接或打开成员项目。
        {:ok, {:error, :vct_link_unresolvable}} ->
          {:noreply, put_flash(socket, :error, Workspace.error_message(:vct_link_unresolvable))}

        # zh_CN: 项目还没有已解析的仓库，任务未启动，提示去项目设置添加仓库。
        {:ok, {:error, :no_resolved_members}} ->
          {:noreply,
           put_flash(socket, :error, Workspace.launch_error_message(:no_resolved_members))}

        {:ok, {:error, reason}} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Failed to start task: %{reason}", reason: inspect(reason))
           )}

        {:error, reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Failed to start task: %{reason}", reason: inspect(reason))
           )}
      end
    end
  end

  # --- GitHub Issues async results ---
  #
  # Messages from EvoDashWeb.ProjectsLive.GitHub's supervised Tasks. The
  # handlers are stale-guarded on project path + node (+ filter state for the
  # issue list) so a result for a previous project/node never lands on the
  # current view.

  def handle({:github_status_result, path, node, result}, socket) do
    {:noreply, GitHub.handle_status_result(socket, path, node, result)}
  end

  def handle({:github_issues_result, path, node, state, result}, socket) do
    {:noreply, GitHub.handle_issues_result(socket, path, node, state, result)}
  end

  def handle({:github_fix_result, path, node, number, result}, socket) do
    {:noreply, GitHub.handle_fix_result(socket, path, node, number, result)}
  end

  # Physical path of the active VCT point — the continuation of
  # PhysicalPath.maybe_spawn/1's supervised `SafeCall.start/4` read. The tag is
  # NESTED, and the result is accepted only for the CURRENT generation, the
  # viewed node and the active point; a node/project switch drops it. Failure
  # leaves `:physical_path` nil, so the settings row renders nothing.
  def handle({{:physical_path_loaded, seq, node, point}, result}, socket) do
    {:noreply, PhysicalPath.handle_result(socket, seq, node, point, result)}
  end

  # Project overview payload — the continuation of Overview.maybe_spawn/1's
  # supervised `SafeCall.start/4` read. The tag is NESTED (that is how
  # `start/4` delivers a multi-element tag), and the result is accepted only for
  # the CURRENT load generation, the viewed node AND the selection's execution
  # path — a selection change (project switch or workspace-point change) or a
  # node switch drops it. An error result leaves both blocks nil, and the render
  # omits them (never a spinner).
  def handle({{:overview_loaded, seq, node, path}, result}, socket) do
    assigns = socket.assigns

    if seq == Map.get(assigns, :overview_load_seq) and
         node == Map.get(assigns, :current_node) and
         path == Overview.scope(assigns).exec_path do
      {git, tasks} =
        case result do
          {:ok, %{git: git, tasks: tasks}} -> {git, tasks}
          _ -> {nil, nil}
        end

      {:noreply, assign(socket, overview_git: git, overview_tasks: tasks)}
    else
      {:noreply, socket}
    end
  end

  # Async node-aware loads spawned by AsyncLoad.maybe_spawn/2 in
  # handle_params/3 (custom agents, canonical model picker reconciliation,
  # remote project config, the VCT projects list + the
  # notified-terminal-id seed). The handler drops stale results (wrong node or
  # active project) in AsyncLoad.handle_result/5, which reports whether it
  # applied anything, then:
  #
  #   * auto-activates the newest-opened project when this was the
  #     no-`?project=` local run (maybe_auto_activate_project/1 — this
  #     replaces the old synchronous mount seed, so the project opens one frame
  #     later with the same end state);
  #   * re-runs GitHub.maybe_check/1: the remote task_mode now arrives via this
  #     continuation, so the remote upstream-detection needs this second kick —
  #     maybe_check is self-guarding (no-ops once a status is present), so the
  #     extra call is harmless on every other path.
  def handle({:async_project_load, node, prev_node_id, path, results}, socket) do
    {socket, applied?} = AsyncLoad.handle_result(socket, node, prev_node_id, path, results)

    socket =
      if applied? && Map.has_key?(results, :task_mode),
        do: ProjectsLive.use_git_task_mode(socket),
        else: socket

    socket =
      if applied? and Map.get(results, :auto_activate?, false) do
        maybe_auto_activate_project(socket)
      else
        socket
      end

    {:noreply,
     socket |> GitHub.maybe_check() |> Overview.maybe_spawn() |> PhysicalPath.maybe_spawn()}
  end

  def handle({{:workspace_opened, seq, node, value}, result}, socket) do
    if seq != socket.assigns[:workspace_open_seq] or
         node != socket.assigns[:current_node] or
         value != socket.assigns[:workspace_open_requested] do
      {:noreply, socket}
    else
      socket =
        socket
        |> assign(:workspace_open_requested, nil)
        |> assign(:remote_project_loading, nil)

      case workspace_result(result) do
        {:ok, entry} ->
          point =
            case entry do
              %{point: p} when is_binary(p) and p != "" -> p
              _ -> value
            end

          params =
            if socket.assigns[:compose_task?] == true,
              do: [project: point, wb_task: "1"],
              else: [project: point]

          to =
            EvoDashWeb.WorkbenchComponent.navigation_path(
              "/projects",
              socket.assigns[:current_node_id],
              params
            )

          socket =
            socket
            |> reload_vct()
            |> ProjectsLive.activate_selection(point)

          {:noreply, push_patch(socket, to: to)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, Workspace.error_message(reason))}
      end
    end
  end

  def handle({{:workspace_saved, seq, node, point, action}, result}, socket) do
    if seq != socket.assigns[:workspace_save_seq] or
         node != socket.assigns[:current_node] or
         point != socket.assigns[:active_project_path] do
      {:noreply, socket}
    else
      socket = assign(socket, :workspace_saving, nil)

      case workspace_result(result) do
        {:ok, entry} ->
          socket =
            socket
            |> reload_vct()
            |> refresh_active_project_name(entry, point)

          case action do
            :add_member ->
              {:noreply, assign(socket, :workspace_member_input, "")}

            :details ->
              # A rename is already visible in `:active_project` (above), so the
              # typed editor inputs can safely reset to the persisted values.
              {:noreply,
               socket
               |> assign(:workspace_name_input, nil)
               |> assign(:workspace_description_input, nil)}

            _ ->
              {:noreply, socket}
          end

        {:error, reason} ->
          # Keep the typed editor inputs (and the pending member text) on
          # screen so the refused value can be corrected and resubmitted.
          {:noreply, put_flash(socket, :error, Workspace.error_message(reason))}
      end
    end
  end

  # The remote activation guard lives in the `{{:workspace_opened, …}, result}`
  # continuation above: `ProjectFlow.request_open/3` records the in-flight value
  # in `@remote_project_loading` (plus its `@workspace_open_seq`), and a result
  # whose seq, node or value no longer matches is dropped.
  # A repeat or OLDER generation for the same config dir is not a new change.
  # The third clause only relaxes generations across a CHANGED dir: the
  # `{:config_reloaded, …}` handler already drops a foreign dir, so this can
  # only see this page's own dir before and after such a change.
  defp stale_config_generation?(nil, _dir, _generation), do: false
  defp stale_config_generation?({dir, handled}, dir, generation), do: generation <= handled
  defp stale_config_generation?(_handled, _dir, _generation), do: false

  # A DEFERRED seed must never take the surface away from work the user has
  # already started: `activate_project/2` CLOSES the project palette (it resets
  # `:project_palette_open` and `:palette_mode`), so a batch that lands AFTER
  # the user opened the palette would yank the open-path form — and its
  # `path-suggestions` datalist — out from under them (the palette is then
  # re-rendered by whatever the next interaction asks for, with the typed path
  # and its suggestions gone). The user chose the palette over the auto-opened
  # project, so auto-activation stands down; it is deliberately NOT retried
  # later, because from then on the user is picking a project themselves.
  defp maybe_auto_activate_project(socket) do
    if socket.assigns.auto_activate_candidate? == true and
         socket.assigns[:project_palette_open] != true and
         is_nil(socket.assigns[:current_node_id]) and
         is_nil(socket.assigns.active_project) do
      case List.first(socket.assigns.projects) do
        %{point: project_path} when is_binary(project_path) ->
          activated = ProjectsLive.activate_selection(socket, project_path)

          if socket.assigns.workbench_open_requested,
            do: ProjectsLive.open_project_palette(activated),
            else: activated

        _ ->
          socket
      end
    else
      socket
    end
  end

  # Normalizes a SafeCall-wrapped workspace answer to `{:ok, entry | nil} |
  # {:error, reason}` (the same unwrap `TasksLive.mutation_result/1` does).
  # `EvoDash.SafeCall.start/4` sends `{tag, run(fun)}`, and the
  # `EvoDashWeb.ProjectsLive.WorkspaceEdit` bodies already answer
  # `{:ok, entry} | {:error, reason}`, so a clean answer is DOUBLE-wrapped:
  # `{:ok, {:ok, entry}}` / `{:ok, {:error, reason}}`, while a caught
  # exit/raise/throw (a transport failure) arrives as `{:error, reason}`.
  # The last clause tolerates an answer that reached the continuation already
  # unwrapped (a direct caller/test of this module) instead of crashing the
  # LiveView on a FunctionClauseError.
  defp workspace_result({:ok, {:ok, entry}}), do: {:ok, entry}
  defp workspace_result({:ok, {:error, reason}}), do: {:error, reason}
  defp workspace_result({:error, reason}), do: {:error, reason}
  defp workspace_result({:ok, entry}), do: {:ok, entry}

  # `:active_project` keeps only the display facts of the selection, and its
  # `name` is derived ONCE at activation. A rename lands in the saved entry and
  # in the VCT roster but not in that assign, so the palette trigger row and the
  # workbench tab title would keep the old name until the next activation.
  # Refresh ONLY the display name: the point (and `active_project_path`) are
  # immutable, so no other assign changes.
  defp refresh_active_project_name(socket, entry, point)
       when is_map(entry) and is_binary(point) do
    case socket.assigns[:active_project] do
      %{point: ^point} = active ->
        assign(
          socket,
          :active_project,
          Map.put(active, :name, Workspace.display_name(entry, point))
        )

      _ ->
        socket
    end
  end

  defp refresh_active_project_name(socket, _entry, _point), do: socket

  # Re-derives the selection's display name from an AUTHORITATIVE roster
  # (`{:projects_loaded, …}`): a selection whose point is still in the roster
  # picks up the entry's current name, a vanished point keeps its last one.
  defp refresh_active_project_name_from(socket, projects) do
    case socket.assigns[:active_project] do
      %{point: point} when is_binary(point) ->
        refresh_active_project_name(socket, Workspace.entry(projects, point), point)

      _ ->
        socket
    end
  end

  # A workspace IS the project: its point is the task/session admission value
  # and its member repositories are read from the loaded workspace entry.
  # Authoritative VCT reload (projects + workspaces) OFF the LiveView process.
  # Bumps BOTH monotonic seqs and delivers through the existing
  # `{:projects_loaded, …}` / `{:workspaces_loaded, …}` messages.
  defp reload_vct(socket) do
    node = socket.assigns[:current_node] || node()
    node_id = socket.assigns[:current_node_id]
    remote? = socket.assigns.remote? == true
    projects_seq = socket.assigns.projects_seq + 1
    parent = self()

    Task.Supervisor.start_child(EvoDash.TaskSupervisor, fn ->
      projects = SafeCall.run(fn -> AsyncLoad.load_projects(remote?, node_id, node) end)
      send(parent, {:projects_loaded, projects_seq, node_id, node, projects})
    end)

    assign(socket, :projects_seq, projects_seq)
  end
end
