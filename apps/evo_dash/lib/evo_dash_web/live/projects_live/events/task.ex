defmodule EvoDashWeb.ProjectsLive.Events.Task do
  @moduledoc """
  Task-form, model-selection, launch, task-management and GitHub-issue events
  of `EvoDashWeb.ProjectsLive`.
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
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2]

  alias EvoGit.TaskRegistry
  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.LLMSelection

  alias EvoDashWeb.ProjectsLive.{
    AsyncLoad,
    GitHub,
    ModelSelectionScope,
    Notifications,
    Overview,
    StatePersistence,
    TaskSubmit,
    Workspace
  }

  # Speed ↔ quality segmented control values (STRING, mirrors :mode). The
  # default "balanced" is the untouched/absent case — see do_task_submit/4.
  @quality_levels ~w(fast balanced high_quality)

  # --- Project overview events (EvoDashWeb.ProjectsLive.Overview) ---

  # PRIMARY overview entry point: leave the overview for the task composer of
  # the SAME selection. `exec_path` is the value task admission takes — a
  # project's absolute OS path, or a workspace's POINT (the core rewrites it to
  # the workspace's physical directory) — never a substituted member path.
  # A selection with no execution path cannot compose anything, so the neutral
  # line asks for a project instead of patching the URL.
  def handle("compose_task", _params, socket) do
    case Overview.scope(socket.assigns).exec_path do
      path when is_binary(path) and path != "" ->
        {:noreply, push_patch(socket, to: overview_compose_url(socket, path))}

      _ ->
        {:noreply,
         put_flash(socket, :info, gettext("Nothing to run here — select a project first."))}
    end
  end

  # --- Task Form Events ---

  def handle("task_change", %{"mode" => mode}, socket) do
    # A genesis mode survives ONLY on a workspace whose selected entry resolves
    # a primary member path (the core routes genesis to that primary member);
    # every other workspace point settles on the evolve default, so a crafted
    # payload or a stale client can never select a genesis mode it cannot run.
    mode =
      TaskSubmit.settle_ui_mode(
        mode,
        socket.assigns.active_project_path,
        Workspace.selected(socket.assigns)
      )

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

  def handle("retry_model_selection", _params, socket) do
    if ModelSelectionScope.pending_remote?(socket.assigns) or
         EvoDashWeb.RemoteGateComponents.gate_active?(socket.assigns) do
      {:noreply, socket}
    else
      # Reuse the scoped loader; failures retain both the choice and pending
      # browser restore, and success alone restores launch readiness.
      {:noreply, AsyncLoad.maybe_spawn(socket, socket.assigns[:current_node_id])}
    end
  end

  def handle("select_provider_profile", %{"provider_profile_id" => id}, socket) do
    change_model_selection(socket, &LLMSelection.select_provider(&1, &2, id))
  end

  def handle("select_provider_profile", _params, socket), do: {:noreply, socket}

  def handle("select_model", %{"model" => model}, socket) do
    change_model_selection(socket, &LLMSelection.select_model(&1, &2, model))
  end

  # Older open tabs send the former flat profile id. Validate explicit ids
  # strictly before migration; reconciliation alone would hide an invalid pin.
  # The empty-string sentinel still means explicit Auto.
  def handle("select_model", %{"model_id" => id}, socket) when is_binary(id) do
    change_model_selection(socket, fn bundle, _current ->
      with {:ok, opts} <- LLMSelection.task_opts(bundle, id) do
        {:ok, Keyword.get(opts, :model_spec, %{})}
      end
    end)
  end

  def handle("select_model", _params, socket), do: {:noreply, socket}

  def handle("select_reasoning_effort", %{"reasoning_effort" => index}, socket) do
    change_model_selection(socket, &LLMSelection.select_reasoning_effort(&1, &2, index))
  end

  def handle("select_reasoning_effort", _params, socket), do: {:noreply, socket}

  def handle("select_agent", %{"agent" => id}, socket) do
    {:noreply,
     socket
     |> assign(:selected_agent_id, id)
     |> StatePersistence.maybe_persist_state()}
  end

  # Speed ↔ quality segmented control. `level` is a STRING from the client
  # (phx-value-level) validated against a whitelist — never String.to_atom
  # (untrusted input, atom-table exhaustion). An unknown value is ignored so
  # the current selection stays.
  def handle("select_quality_level", %{"level" => level}, socket)
      when level in @quality_levels do
    {:noreply,
     socket
     |> assign(:quality_level, level)
     |> StatePersistence.maybe_persist_state()}
  end

  def handle("select_quality_level", _params, socket), do: {:noreply, socket}
  # Persist-agent-state toggle. The checkbox carries no
  # `name`/`form` association, so the assign is the single source of truth: a
  # click on a CHECKED checkbox sends `%{"value" => "true"}` while an
  # UNCHECKED click omits the `"value"` key entirely.
  def handle("toggle_persist_agent_state", params, socket) do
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

  def handle("open_github_issues", _params, socket) do
    {:noreply, GitHub.open_modal(socket)}
  end

  def handle("close_github_modal", _params, socket) do
    {:noreply, GitHub.close_modal(socket)}
  end

  def handle("github_filter_state", %{"state" => state}, socket) do
    {:noreply, GitHub.filter_state(socket, state)}
  end

  def handle("github_fix_issue", %{"number" => number}, socket) do
    {:noreply, GitHub.fix_issue(socket, number)}
  end

  def handle("task_submit", %{"prompt" => prompt, "mode" => combined_mode} = params, socket) do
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

  def handle("cancel_task", %{"task_id" => task_id}, socket) do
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
  def handle("clear_task_history", _params, socket) do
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

  def handle("delete_task", %{"task_id" => task_id}, socket) do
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

  # ---------------------------------------------------------------------------
  # Task launch + picker helpers (only the clauses above use them)
  # ---------------------------------------------------------------------------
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
    entry = Workspace.selected(socket.assigns)

    # Same entry-aware settle as build_opts/6 below, so the `{task_type, mode}`
    # pair handed to `start_task` always agrees with the built opts: a genesis
    # request survives only on a workspace with a resolvable primary member.
    {task_type, mode} = TaskSubmit.mode(combined_mode) |> TaskSubmit.settle(path, entry)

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
end
