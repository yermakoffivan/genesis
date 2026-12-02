defmodule EvoDashWeb.LiveHooks.NodeAware do
  @moduledoc """
  On-mount hook and helpers for node-aware navigation in the dashboard.

  This module provides the "spatial" glue for SSH Remote Development (Phase 2):
  it reads the `?node=` query param, resolves it to a saved connection target,
  and exposes the current node context (`@current_node`, `@current_node_name`,
  `@current_node_id`, `@remote_status`) to every LiveView and the shared layout.

  Active Tasks is a cross-project feed scoped to the viewed target and BEAM
  node. Available scopes seed their exact `EvoDash.ActiveTasks` snapshot; a
  known pending target can also retain its exact mount seed, but cannot load
  tasks or apply results. Transitions to a gated scope clear the previous
  rows. One async loader catches up on connected mounts and available scope
  transitions, and task broadcasts refresh it through the existing debounce.
  A result applies only to the matching scope and latest request.
  Conversations has its own loader and scope guard in
  `EvoDashWeb.HomeLive.SessionList`.
  """

  import Phoenix.Component, only: [assign: 3, assign_new: 3]
  import Phoenix.LiveView, only: [attach_hook: 4]

  require Logger

  alias EvoDash.WorkbenchSidebarCache
  alias EvoGit.TaskRegistry
  alias EvoDashWeb.HomeLive.SessionList

  @remote_connections_topic "remote_connections"
  @tasks_topic "tasks"

  # Includes idle interactive sessions and resumable paused tasks; :completed
  # supplies the review bucket. The store uses these statuses as its SQL filter.
  @active_statuses [
    :running,
    :pending,
    :finalizing,
    :cancelling,
    :awaiting_input,
    :pausing,
    :paused,
    :completed
  ]

  @doc """
  Seeds the sidebar synchronously and starts the connected-only catch-up loads.

  Explicitly local mounts catch up here; requested remote scopes defer the load
  until `assign_node/3` knows whether the page preserves an unresolved target.
  """
  def on_mount(:default, params, _session, socket) do
    local? = params["node"] in [nil, "", "local"]
    seed = mount_tasks_seed(params["node"], local?)
    {targets, statuses} = WorkbenchSidebarCache.get(socket, :remote_context) || {[], %{}}

    socket =
      socket
      |> assign_new(:current_node, fn -> node() end)
      |> assign_new(:current_node_name, fn -> "Local" end)
      |> assign_new(:current_node_id, fn -> nil end)
      |> assign_new(:remote_status, fn -> nil end)
      |> assign_new(:remote_targets, fn -> targets end)
      |> assign_new(:connection_statuses, fn -> statuses end)
      |> assign_new(:remote_context_seq, fn -> 0 end)
      |> assign_new(:tasks_reload_pending, fn -> false end)
      |> assign_new(:tasks_load_seq, fn -> 0 end)
      |> assign(:node_aware_mounted, true)
      |> assign(:tasks_node_loaded, if(local?, do: {nil, node()}))
      |> seed_active_tasks(seed)
      |> assign_new(:session_list, fn -> [] end)
      |> assign_new(:session_list_loading, fn -> false end)
      |> assign_new(:session_list_error, fn -> nil end)
      |> assign_new(:session_list_seq, fn -> 0 end)
      |> attach_hook(:node_aware_active_tasks, :handle_info, &handle_info/2)

    socket =
      if Phoenix.LiveView.connected?(socket) do
        Phoenix.PubSub.subscribe(EvoGit.PubSub, @remote_connections_topic)
        Phoenix.PubSub.subscribe(EvoGit.PubSub, @tasks_topic)
        socket = request_remote_context_load(socket)

        # The hub supplies first paint, not freshness: task broadcasts do not
        # replay after reconnect. Refresh even when this snapshot was warm.
        if local? do
          socket |> load_running_and_pending_tasks() |> SessionList.sync_context()
        else
          socket
        end
      else
        socket
      end

    {:cont, socket}
  end

  @doc """
  Refreshes the current available Active Tasks scope asynchronously without
  replacing the displayed snapshot until a successful result arrives.
  """
  def load_running_and_pending_tasks(socket), do: request_tasks_load(socket)

  @doc """
  Reads status-filtered summaries and returns `{running, pending}`.

  A selected remote target on the local BEAM never reads the local store.
  This may exit and must run inside `EvoDash.SafeCall.run/1`.
  """
  def fetch_active_tasks(current_node, current_node_id) do
    if current_node_id != nil and current_node == node() do
      {[], []}
    else
      summaries =
        if current_node == node() do
          TaskRegistry.list_tasks_summary(@active_statuses)
        else
          EvoDash.NodeContext.list_tasks_summary(current_node, @active_statuses)
        end

      partition_active_tasks(summaries)
    end
  end

  @doc """
  Socket-based wrapper of `fetch_active_tasks/2` — reads `current_node`
  (falling back to `node()`) and `current_node_id` from the socket assigns.
  Kept for API compatibility.
  """
  def fetch_active_tasks(socket) do
    fetch_active_tasks(socket.assigns[:current_node] || node(), socket.assigns[:current_node_id])
  end

  @doc """
  Partitions status-filtered summaries into live tasks and review candidates.

  Review candidates are unreviewed, completed tasks with a review route, sorted
  newest first with a Unix epoch fallback when both timestamps are absent.
  """
  def partition_active_tasks(summaries) do
    running_tasks =
      Enum.filter(
        summaries,
        &(&1.status in [
            :running,
            :pending,
            :finalizing,
            :cancelling,
            :awaiting_input,
            :pausing,
            :paused
          ])
      )

    pending_tasks =
      summaries
      |> Enum.filter(fn task ->
        task.status == :completed and is_nil(task.review_status) and show_review_button?(task)
      end)
      |> Enum.sort_by(
        &(&1.finished_at || &1.started_at || ~U[1970-01-01 00:00:00Z]),
        {:desc, DateTime}
      )

    {running_tasks, pending_tasks}
  end

  @doc """
  Async sidebar reload used by ProjectsLive's task-mutation event handlers
  (task_submit, cancel_task, clear_task_history, delete_task, GitHub-issue
  fix). Spawns the same supervised fetch as `load_running_and_pending_tasks/1`
  and returns the socket unchanged; the fresh `:running_tasks`/`:pending_tasks`
  arrive via the attached `:handle_info` hook.
  """
  def assign_active_tasks(socket), do: request_tasks_load(socket)

  @doc """
  Initiates a remote-node connect asynchronously on EvoDash.TaskSupervisor —
  never blocks the LiveView/LiveComponent process.

  Terminal outcomes arrive via "remote_connections" broadcasts handled by
  handle_connection_status/2; connect results therefore need no socket action.
  Only synchronous connect errors (arms that never broadcast: subsystem
  unavailable, unknown target, manager-start failure) are sent back as a
  self-message `{:remote_connect_result, target_id, {:error, reason}}` so the
  page can surface them (the remote-connection gate would otherwise never
  reconcile). Pages must handle that message (narrow clause or catch-all).
  """
  def initiate_remote_connect(socket, target_id) when is_binary(target_id) do
    view_pid = self()

    # The SPAWN itself is guarded too: `Task.Supervisor.start_child/2` is a
    # `GenServer.call` to the supervisor and exits if it is down. A failed
    # spawn is a no-op (nothing to report — the page's gate keeps whatever
    # status it had and the next broadcast reconciles).
    _ =
      EvoDash.SafeCall.run(fn ->
        Task.Supervisor.start_child(EvoDash.TaskSupervisor, fn ->
          case EvoDash.SafeCall.run(fn -> EvoDash.NodeContext.connect(target_id) end) do
            {:ok, {:ok, _phase}} ->
              # Terminal outcome arrives via the `"remote_connections"` broadcast.
              :ok

            {:ok, {:error, reason}} ->
              send(view_pid, {:remote_connect_result, target_id, {:error, reason}})
              send(view_pid, {:node_aware_refresh_connections, target_id})

            {:error, reason} ->
              # The connect call EXITED (dead/hung connection manager) or raised.
              # Report it exactly like a synchronous connect error so the page's
              # gate can reconcile instead of waiting forever, and ask the hook
              # to re-derive the connection assigns from the (guarded) manager —
              # this arm never produces a `"remote_connections"` broadcast, so
              # nothing else would refresh them.
              send(view_pid, {:remote_connect_result, target_id, {:error, reason}})
              send(view_pid, {:node_aware_refresh_connections, target_id})

            {:ok, other} ->
              # Unexpected arm — still a failed connect as far as the UI is
              # concerned; never crash the spawned task (page would wait forever).
              send(
                view_pid,
                {:remote_connect_result, target_id, {:error, {:unexpected_result, other}}}
              )

              send(view_pid, {:node_aware_refresh_connections, target_id})
          end
        end)
      end)

    socket
  end

  def initiate_remote_connect(socket, nil), do: socket

  # The bookkeeping load is independent of the viewed node; the sequence alone
  # guards its result. Like the task loader, even two failed spawns settle.
  defp request_remote_context_load(socket) do
    view_pid = self()
    current_node = socket.assigns[:current_node] || node()
    current_node_id = socket.assigns[:current_node_id]
    seq = Map.get(socket.assigns, :remote_context_seq, 0) + 1

    socket = assign(socket, :remote_context_seq, seq)

    case retry_spawn_once(fn ->
           spawn_remote_context_load(view_pid, seq, current_node, current_node_id)
         end) do
      {:ok, _pid} ->
        socket

      {:error, reason} ->
        Logger.warning(
          "NodeAware: node-context load could not be spawned after 2 attempts " <>
            "(seq #{seq}, node #{inspect(current_node)}): #{inspect(reason)}"
        )

        send(
          view_pid,
          {:node_aware_remote_context, seq, current_node_id, current_node,
           {:error, {:spawn_failed, reason}}}
        )

        socket
    end
  end

  defp request_tasks_load(socket) do
    case tasks_loader_scope(socket) do
      nil -> socket
      scope -> request_tasks_load(socket, scope)
    end
  end

  # A mounted dead render is seed-only. Sockets driven through assign_node/3
  # outside a mount still exercise the scoped loader in isolation.
  defp tasks_loader_scope(%{assigns: %{active_tasks_seed: seed} = assigns} = socket) do
    scope = available_tasks_scope(assigns)

    if scope == seed and
         (not Map.has_key?(assigns, :node_aware_mounted) or Phoenix.LiveView.connected?(socket)),
       do: scope
  end

  # The public load and apply helpers also support bare sockets with no scope sync.
  defp tasks_loader_scope(socket), do: tasks_node_context(socket.assigns)

  # The one async task loader: exits settle through SafeCall, and failure to
  # start either attempt settles via the same result handler.
  defp request_tasks_load(socket, {current_node_id, current_node}) do
    view_pid = self()
    seq = Map.get(socket.assigns, :tasks_load_seq, 0) + 1

    socket = assign(socket, :tasks_load_seq, seq)

    case retry_spawn_once(fn ->
           spawn_tasks_load(view_pid, seq, current_node, current_node_id)
         end) do
      {:ok, _pid} ->
        socket

      {:error, reason} ->
        Logger.warning(
          "NodeAware: sidebar active-tasks load could not be spawned after 2 attempts " <>
            "(seq #{seq}, node #{inspect(current_node)}): #{inspect(reason)}"
        )

        send(
          view_pid,
          {:node_aware_active_tasks, seq, current_node_id, current_node,
           {:error, {:spawn_failed, reason}}}
        )

        socket
    end
  end

  # ONE immediate re-attempt, shared by both async loaders: the SHARED
  # supervisor may have been restarting when the first call landed, so a
  # transient `:noproc`/call timeout is the recoverable case. Returns the second
  # attempt's own outcome.
  defp retry_spawn_once(spawn) do
    case spawn.() do
      {:ok, pid} -> {:ok, pid}
      {:error, _first_reason} -> spawn.()
    end
  end

  # The supervisor the sidebar loads run on — a seam so a test can point ONE
  # test's process tree at an unknown/dead supervisor name and pin the
  # spawn-failure settlement above (`EvoDash.Test.Seam.put/2`). Default-inert:
  # production writes nothing, so this is `EvoDash.TaskSupervisor`.
  defp task_supervisor,
    do: EvoDash.Seam.get(:node_aware_task_supervisor, EvoDash.TaskSupervisor)

  # Spawns ONE `fetch_active_tasks/2` child that sends its tagged result to
  # `view_pid` before exiting.
  defp spawn_tasks_load(view_pid, seq, current_node, current_node_id) do
    spawn_fetch(
      fn -> fetch_active_tasks(current_node, current_node_id) end,
      fn result ->
        send(view_pid, {:node_aware_active_tasks, seq, current_node_id, current_node, result})
      end
    )
  end

  # Spawns ONE node-context child (both registry lookups in one guarded call)
  # that sends its tagged result to `view_pid` before exiting.
  defp spawn_remote_context_load(view_pid, seq, current_node, current_node_id) do
    spawn_fetch(
      fn ->
        {EvoDash.NodeContext.list_targets(), EvoDash.NodeContext.connection_status()}
      end,
      fn result ->
        send(
          view_pid,
          {:node_aware_remote_context, seq, current_node_id, current_node, result}
        )
      end
    )
  end

  # The ONE spawn boundary for both async loaders: runs `fetch` (guarded) in a
  # child on `task_supervisor/0` and hands its result to `report`, which sends
  # the tagged message. Returns `{:ok, pid}` or `{:error, reason}`; the spawn
  # call itself is guarded because `Task.Supervisor.start_child/2` is a
  # `GenServer.call` that EXITS on a dead/unknown supervisor.
  defp spawn_fetch(fetch, report) do
    EvoDash.SafeCall.run(fn ->
      Task.Supervisor.start_child(task_supervisor(), fn ->
        result = EvoDash.SafeCall.run(fetch)
        report.(result)
      end)
    end)
    |> normalize_spawn()
  end

  defp normalize_spawn({:ok, {:ok, pid}}) when is_pid(pid), do: {:ok, pid}
  defp normalize_spawn({:ok, other}), do: {:error, other}
  defp normalize_spawn({:error, reason}), do: {:error, reason}

  @doc """
  Applies an async task result only for the latest request and available scope.

  A matching result clears the debounce flag. Successful lists are sanitized,
  written to the hub, and assigned; errors retain the same-scope snapshot.
  The legacy bare `{running, pending}` payload is also accepted.
  """
  def handle_tasks_result(socket, {:node_aware_active_tasks, seq, node_id, node, result}) do
    scope = {node_id, node}

    if seq == Map.get(socket.assigns, :tasks_load_seq, 0) and tasks_loader_scope(socket) == scope do
      socket
      |> assign(:tasks_reload_pending, false)
      |> apply_active_tasks(node_id, node, result)
    else
      socket
    end
  end

  @doc """
  Applies an async node-context load result (`:remote_targets` +
  `:connection_statuses`) — PURE socket in/out, the testable seam of the
  attached `:handle_info` hook.

  Drops the result when `seq` != the current `:remote_context_seq` assign (a
  newer load was spawned). The node context carried in the message is NOT part
  of the guard on purpose: saved targets and connection statuses are
  node-INDEPENDENT bookkeeping (they describe THIS dashboard's own connections),
  so a node switch mid-flight must not throw the target list away.

  On `{:ok, {targets, statuses}}` both assigns are set (non-list targets /
  non-map statuses are rejected in favour of the last-known value, so a
  malformed payload can never crash the layout). On `{:error, reason}` the
  last-known values are KEPT — a failed lookup must not empty the node
  selector. Never raises.
  """
  def handle_remote_context_result(
        socket,
        {:node_aware_remote_context, seq, _node_id, _node, result}
      ) do
    if seq != Map.get(socket.assigns, :remote_context_seq, 0) do
      socket
    else
      apply_remote_context(socket, result)
    end
  end

  @doc """
  Attached `:handle_info` hook (installed by `on_mount/4` via
  `attach_hook(:node_aware_active_tasks, :handle_info, &handle_info/2)`).

  Intercepts the two async loader results and routes them through their
  stale-guards (`handle_tasks_result/2`, `handle_remote_context_result/2`),
  returning `{:halt, socket}` so the LiveView's own `handle_info` never sees
  them. All other messages pass through with `{:cont, socket}` (the LiveView's
  own `handle_info` runs as usual — e.g. `:node_aware_reload_tasks`).
  """
  def handle_info(:remote_targets_changed, socket),
    do: {:halt, request_remote_context_load(socket)}

  def handle_info({:node_aware_active_tasks, _seq, _node_id, _node, _result} = message, socket) do
    {:halt, handle_tasks_result(socket, message)}
  end

  def handle_info(
        {:node_aware_remote_context, _seq, _node_id, _node, _result} = message,
        socket
      ) do
    {:halt, handle_remote_context_result(socket, message)}
  end

  # Internal nudge from `initiate_remote_connect/2` when a connect attempt fails
  # on an arm that never broadcasts: re-derive the connection assigns so the
  # remote-connection gate reflects the manager's CURRENT truth instead of the
  # stale `:connecting` value it may still be showing. Consumed here (the
  # LiveView cannot assign from the spawned task); pages get their own
  # `{:remote_connect_result, ...}` message for the error flash.
  def handle_info({:node_aware_refresh_connections, target_id}, socket) do
    {:halt, refresh_remote_assigns(socket, target_id)}
  end

  # Conversation-list result for the layout sidebar. The tag is NESTED inside
  # the message's first element (`{{:session_list_loaded, seq, node}, result}`);
  # `EvoDashWeb.HomeLive.SessionList.applied/4` owns the seq + node stale
  # guards and the loading/error bookkeeping, so the hook only routes it.
  def handle_info({{:session_list_loaded, seq, node}, result}, socket) do
    {:halt, SessionList.applied(socket, seq, node, result)}
  end

  # Every page refreshes its sidebar conversations whenever the 300 ms task
  # broadcast debounce fires. `{:cont, ...}` (NOT halt) is deliberate: the
  # LiveView's own `handle_info(:node_aware_reload_tasks, ...)` clause must
  # still run its task reload.
  def handle_info(:node_aware_reload_tasks, socket) do
    {:cont, SessionList.refresh(socket)}
  end

  def handle_info(_message, socket) do
    {:cont, socket}
  end

  # Applies a tagged sidebar-load payload to the socket (see
  # `handle_tasks_result/2`). Total: every payload shape is handled.
  defp apply_active_tasks(socket, node_id, node, {:ok, {running, pending}})
       when is_list(running) and is_list(pending) do
    write_active_tasks(socket, node_id, node, running, pending)
  end

  # Legacy/defensive bare `{running, pending}` payload (the pre-tagging shape).
  defp apply_active_tasks(socket, node_id, node, {running, pending})
       when is_list(running) and is_list(pending) do
    write_active_tasks(socket, node_id, node, running, pending)
  end

  # `{:error, reason}` (store/RPC timeout or exit) and any unexpected payload:
  # keep the last-known sidebar state — a failed load never wipes the lists.
  defp apply_active_tasks(socket, _node_id, _node, _result), do: socket

  # Keep malformed rows out of both the hub and the renderer.
  defp write_active_tasks(socket, node_id, node, running, pending) do
    running = sanitize_tasks(running)
    pending = sanitize_tasks(pending)
    EvoDash.ActiveTasks.put(node_id, node, running, pending)

    socket
    |> assign(:running_tasks, running)
    |> assign(:pending_tasks, pending)
  end

  # Applies a tagged node-context payload (see `handle_remote_context_result/2`).
  defp apply_remote_context(socket, {:ok, {targets, statuses}}) do
    socket
    |> assign(
      :remote_targets,
      if(is_list(targets), do: targets, else: Map.get(socket.assigns, :remote_targets, []))
    )
    |> assign(
      :connection_statuses,
      if(is_map(statuses),
        do: statuses,
        else: Map.get(socket.assigns, :connection_statuses, %{})
      )
    )
    |> remember_remote_context()
  end

  defp apply_remote_context(socket, _result), do: socket

  defp remember_remote_context(
         %{assigns: %{remote_targets: targets, connection_statuses: statuses}} = socket
       ) do
    WorkbenchSidebarCache.put(socket, :remote_context, {targets, statuses})
    socket
  end

  defp remember_remote_context(socket), do: socket

  @doc """
  Returns `true` when the finished task has a review route.

  Deliberately does NOT inspect the task result for changes (a task whose
  primary repo is unchanged but whose other member repositories changed is
  reviewable). Every FINISHED status — `:completed`, `:cancelled` and `:failed` —
  qualifies, EXCEPT repo-less `:reflect` tasks, which have no code review and are
  excluded explicitly.

  This is the ROUTE predicate, not the triage rule: the sidebar's "Needs review"
  bucket stays `:completed` + nil `review_status` + a live branch
  (`partition_active_tasks/1`), so a `:failed` (or `:cancelled`) task gets a
  review route without entering the triage queue.

  Summary/map-based: reads only the summary contract keys (`status`, `type`).
  Must NEVER read `result` from summary maps — the summary projection drops it.
  """
  def show_review_button?(%{status: status, type: :reflect})
      when status in [:completed, :cancelled, :failed],
      do: false

  def show_review_button?(%{status: status}) when status in [:completed, :cancelled, :failed],
    do: true

  def show_review_button?(_), do: false

  @doc """
  Resolves `?node=` and synchronizes the scoped task and conversation sidebars.

  Known disconnected targets keep their id and remain gated. Unknown targets
  fall back to local unless `:preserve_unresolved?` is enabled. Sidebar reads
  are asynchronous; the scope and its warm seed are assigned synchronously.
  """
  def assign_node(socket, params, opts \\ []) do
    node_param = params["node"]
    preserve_unresolved? = Keyword.get(opts, :preserve_unresolved?, false)
    previous_assigns = socket.assigns
    context = resolve_node_context(node_param)

    socket =
      case context do
        :local
        when preserve_unresolved? and is_binary(node_param) and node_param not in ["", "local"] ->
          socket
          |> assign(:current_node, node())
          |> assign(:current_node_name, node_param)
          |> assign(:current_node_id, node_param)
          |> assign(:remote_status, %{phase: :error, error: :not_found})

        :local ->
          socket
          |> assign(:current_node, node())
          |> assign(:current_node_name, "Local")
          |> assign(:current_node_id, nil)
          |> assign(:remote_status, nil)

        {:remote, target, remote_node, status} ->
          socket
          |> assign(:current_node, remote_node)
          |> assign(:current_node_name, target.name)
          |> assign(:current_node_id, node_param)
          |> assign(:remote_status, status)

        {:pending, target, status} ->
          socket
          |> assign(:current_node, node())
          |> assign(:current_node_name, target.name)
          |> assign(:current_node_id, node_param)
          |> assign(:remote_status, status)
      end

    socket
    |> sync_active_tasks(match?({:pending, _, _}, context))
    |> SessionList.sync_context(previous_assigns)
  end

  defp resolve_node_context(node_param) when node_param in [nil, "", "local"], do: :local

  defp resolve_node_context(node_param) do
    case safe_get_target(node_param) do
      {:ok, target} ->
        status = remote_status(target.id)

        case advertised_remote_node(status) do
          nil -> {:pending, target, status}
          beam -> {:remote, target, String.to_atom(beam), status}
        end

      {:error, _reason} ->
        :local
    end
  end

  # Exit-safe `EvoDash.NodeContext.get_target/1`: `{:ok, target}` |
  # `{:error, reason}`. A dead registry (`GenServer.call` timeout / dead target
  # → an EXIT) becomes `{:error, {:exit, reason}}`, which callers treat as
  # "unknown id" (safe local fallback).
  defp safe_get_target(node_param) do
    case EvoDash.SafeCall.run(fn -> EvoDash.NodeContext.get_target(node_param) end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp advertised_remote_node(%{phase: :connected, node: beam})
       when is_binary(beam) and beam != "",
       do: beam

  defp advertised_remote_node(_status), do: nil

  defp mount_tasks_seed(_node_param, true), do: {nil, node()}

  defp mount_tasks_seed(node_param, false) do
    case resolve_node_context(node_param) do
      {:remote, _, beam, _} when beam != node() -> {node_param, beam}
      {:pending, _, _} -> {:pending, {node_param, node()}}
      _ -> nil
    end
  end

  defp tasks_node_context(assigns),
    do: {assigns[:current_node_id], assigns[:current_node] || node()}

  defp available_tasks_scope(%{current_node_id: nil, current_node: beam}) when beam == node(),
    do: {nil, beam}

  # The selected target can still carry its previous BEAM name until params
  # are resolved again. Never read or apply that scope while it is gated.
  defp available_tasks_scope(%{
         current_node_id: target,
         current_node: beam,
         remote_status: %{phase: :connected, node: advertised}
       })
       when is_binary(target) and is_atom(beam) and beam not in [nil, node()] do
    if Atom.to_string(beam) == advertised, do: {target, beam}
  end

  defp available_tasks_scope(_assigns), do: nil

  defp sync_active_tasks(socket, pending?) do
    scope = available_tasks_scope(socket.assigns)
    node_context = tasks_node_context(socket.assigns)
    previous_seed = Map.fetch(socket.assigns, :active_tasks_seed)

    # Keep an exact pending mount seed only while still on that same pending
    # target. Compare with the displayed seed, not re-derived old availability:
    # the connection status can already have changed before params re-resolve.
    seed =
      case previous_seed do
        {:ok, {:pending, ^node_context} = seed} when pending? -> seed
        _ -> scope
      end

    seed_changed? = previous_seed != {:ok, seed}
    node_changed? = socket.assigns[:tasks_node_loaded] != node_context

    socket = assign(socket, :tasks_node_loaded, node_context)
    socket = if seed_changed?, do: seed_active_tasks(socket, seed), else: socket

    # The mount seed and the mount fetch are separate: a warm remote mount
    # already has its rows, but still needs its first resolved connected read.
    if seed_changed? or node_changed?, do: request_tasks_load(socket), else: socket
  end

  defp seed_active_tasks(socket, seed) do
    {running, pending} = hub_snapshot(seed)

    socket
    |> assign(:active_tasks_seed, seed)
    |> assign(:running_tasks, running)
    |> assign(:pending_tasks, pending)
  end

  defp hub_snapshot(nil), do: {[], []}
  defp hub_snapshot({:pending, key}), do: hub_snapshot(key)

  defp hub_snapshot({node_id, node}) do
    case EvoDash.ActiveTasks.get(node_id, node) do
      {:ok, {running, pending}} -> {sanitize_tasks(running), sanitize_tasks(pending)}
      :empty -> {[], []}
    end
  end

  # Both the hub and async payloads can contain malformed rows.
  defp sanitize_tasks(tasks) when is_list(tasks), do: Enum.filter(tasks, &is_map/1)

  defp sanitize_tasks(_), do: []

  # Exit-safe refresh of the `:connection_statuses` assign (the map of every
  # saved target's live status) — the connected-mount load and this broadcast
  # handler are the only writers. `EvoDash.NodeContext.connection_status/0` fans
  # out over the running connection managers, so a hung/dead one EXITS the
  # caller; `EvoDash.SafeCall.run/2` captures that and the LAST-KNOWN map is
  # kept (never emptied — a transient failure must not make every target look
  # disconnected in the node selector). A non-map payload is likewise ignored.
  defp refresh_connection_statuses(socket) do
    previous = Map.get(socket.assigns, :connection_statuses, %{})

    statuses =
      EvoDash.SafeCall.run(fn -> EvoDash.NodeContext.connection_status() end, previous)

    socket
    |> assign(:connection_statuses, if(is_map(statuses), do: statuses, else: previous))
    |> remember_remote_context()
  end

  # Re-derives the connection assigns after a failed connect attempt:
  # `:connection_statuses` always, plus `:remote_status` when the failed target
  # is the node the page is viewing. Both reads are `EvoDash.SafeCall`-guarded
  # (a hung manager must not crash the LiveView) and both keep the last-known
  # value on failure.
  defp refresh_remote_assigns(socket, target_id) do
    socket = refresh_connection_statuses(socket)

    if Map.get(socket.assigns, :current_node_id) == target_id do
      assign_remote_status(socket, remote_status(target_id))
    else
      socket
    end
  end

  defp assign_remote_status(socket, status) do
    socket
    |> assign(:remote_status, status)
    |> sync_active_tasks(is_nil(advertised_remote_node(status)))
    |> SessionList.sync_context(socket.assigns)
  end

  # Derives the `:remote_status` assign for a remote node param from the
  # connection manager's current status. `EvoDash.NodeContext.connection_status/1`
  # returns a `%{phase: ...}` map when the connection subsystem is available;
  # any other result (the `:disconnected` atom when the subsystem is
  # unavailable, an empty `%{}` fallback) maps to a well-formed disconnected
  # status map so callers always receive a map with a `:phase` key.
  #
  # EXIT-SAFE: a hung/dead connection manager EXITS the caller (a `GenServer.call`
  # timeout is an exit, not a raise), so the lookup runs inside
  # `EvoDash.SafeCall.run/2` with `nil` as the fallback — which maps to the
  # disconnected status below. This runs on the `handle_params` path (dead render
  # included), so it must never take the page down.
  defp remote_status(node_param) do
    case EvoDash.SafeCall.run(fn -> EvoDash.NodeContext.connection_status(node_param) end, nil) do
      %{phase: _} = status -> status
      _ -> %{phase: :disconnected, last_error: nil}
    end
  end

  @doc """
  Returns the display name for the current node from a map of assigns.

  Falls back to `"Local"` when the assign is absent.
  """
  def current_node_display_name(assigns) do
    Map.get(assigns, :current_node_name) || "Local"
  end

  @doc """
  Builds the `?node=` query-string suffix for the current node context.

  Returns `""` when on the local node, otherwise `"?node=<id>"`.
  """
  def node_query_param(assigns) do
    case Map.get(assigns, :current_node_id) do
      nil -> ""
      id -> "?node=" <> id
    end
  end

  @doc """
  Refreshes connection status and the selected target's sidebar availability.

  An actual connect, disconnect or BEAM identity change for the selected target
  patches the current URL so the page can re-resolve all its node-specific data.
  Duplicate and non-selected statuses do not trigger a patch.
  """
  def handle_connection_status(
        socket,
        {:remote_connection_status, target_id, %{phase: :bootstrapping} = status}
      ) do
    statuses = Map.put(socket.assigns[:connection_statuses] || %{}, target_id, status)
    socket = socket |> assign(:connection_statuses, statuses) |> remember_remote_context()

    socket =
      if target_id == socket.assigns[:current_node_id],
        do: assign_remote_status(socket, status),
        else: socket

    {:noreply, socket}
  end

  def handle_connection_status(socket, {:remote_connection_status, target_id, status}) do
    socket = refresh_connection_statuses(socket)

    current_node_id = socket.assigns[:current_node_id]

    # Recompute `:remote_status` from the live connection manager so a
    # connecting→error (or any other phase) change updates the gate immediately,
    # without waiting for a push_patch-triggered `handle_params` re-run.
    socket =
      if current_node_id != nil do
        assign_remote_status(socket, remote_status(current_node_id))
      else
        socket
      end

    current_node = socket.assigns[:current_node]

    transition? =
      current_node_id == target_id and
        case status do
          %{phase: :connected, node: remote_node}
          when is_binary(remote_node) and remote_node != "" ->
            current_node == node() or Atom.to_string(current_node) != remote_node

          %{phase: phase} when phase in [:disconnected, :error] ->
            # remote → local: only a transition when the page is currently
            # showing remote data (a disconnect/error for a node already
            # showing local/pending data is not a reload-worthy transition).
            current_node != node()

          # :connecting, :bootstrapping, and other phases are not reload-worthy
          # transitions — the page is already showing local/pending data.
          _ ->
            false
        end

    if transition? do
      # Re-invoke handle_params by patching the current path with the ?node=
      # param. handle_params calls assign_node → resolve_node_context, which
      # now resolves to {:remote, ...} (on :connected) or :local (on
      # disconnect/error), and then reloads all page-specific data.
      #
      # The patch OBEYS the node-switch URL rule: the params are spliced INTO
      # the page's current query string (`@current_path` may carry page state —
      # `/tasks?status=needs_review` keeps its filters there), so a
      # connection-status transition never resets the view. The reconnect
      # params (a focused task, a settings category) join it the same way.
      path = socket.assigns[:current_path] || "/"

      params =
        for {key, value} <- socket.assigns[:workbench_reconnect_params] || %{},
            is_binary(value),
            do: {key, value}

      to = path |> put_query_params(params) |> put_node_param(current_node_id)
      {:noreply, Phoenix.LiveView.push_patch(socket, to: to)}
    else
      {:noreply, socket}
    end
  end

  # Fallback for unexpected message shapes — just refresh statuses (and the
  # `:remote_status` gate when a remote context is selected).
  def handle_connection_status(socket, _message) do
    socket = refresh_connection_statuses(socket)

    socket =
      if socket.assigns[:current_node_id] != nil do
        assign_remote_status(socket, remote_status(socket.assigns[:current_node_id]))
      else
        socket
      end

    {:noreply, socket}
  end

  @doc "Schedules a debounced sidebar reload for task broadcasts from the viewed node."
  def handle_task_info(socket, {:task_updated, _task_id, _status, node}) do
    if event_from_current_node?(socket.assigns, node) do
      {:noreply, debounce_task_reload(socket)}
    else
      # Foreign-node event — dropped before the debounce is scheduled so it
      # never triggers a UI update on the currently-viewed node.
      {:noreply, socket}
    end
  end

  def handle_task_info(socket, {:task_deleted, _task_id, node}) do
    if event_from_current_node?(socket.assigns, node) do
      {:noreply, debounce_task_reload(socket)}
    else
      # Foreign-node event — dropped before the debounce is scheduled so it
      # never triggers a UI update on the currently-viewed node.
      {:noreply, socket}
    end
  end

  @doc "Returns whether a broadcast belongs to the viewed BEAM node (default: local)."
  def event_from_current_node?(assigns, event_node) when is_atom(event_node) do
    event_node == Map.get(assigns, :current_node, node())
  end

  @doc """
  Schedules `:node_aware_reload_tasks` once per debounce window.

  The delay is `:node_aware_reload_debounce_ms` (default 300 ms).
  """
  def debounce_task_reload(socket) do
    if Map.get(socket.assigns, :tasks_reload_pending, false) do
      # A reload is already scheduled — drop this intermediate broadcast.
      socket
    else
      # Delay resolved AT CALL TIME from the `:node_aware_reload_debounce_ms`
      # app-env seam (test seam; default 300 ms is the production behaviour).
      debounce_ms = Application.get_env(:evo_dash, :node_aware_reload_debounce_ms, 300)
      Process.send_after(self(), :node_aware_reload_tasks, debounce_ms)
      Phoenix.Component.assign(socket, :tasks_reload_pending, true)
    end
  end

  @doc "Executes the debounced sidebar refresh and clears the pending flag."
  def reload_tasks(socket) do
    socket
    |> load_running_and_pending_tasks()
    |> Phoenix.Component.assign(:tasks_reload_pending, false)
  end

  @doc """
  Clears the `:tasks_reload_pending` flag without reloading. Returns the
  socket. Used by LiveViews that perform their own custom reload instead of
  calling `reload_tasks/1`.
  """
  def clear_task_reload_pending(socket) do
    Phoenix.Component.assign(socket, :tasks_reload_pending, false)
  end

  @doc """
  Builds a `push_patch` to the current page path with the `?node=` param,
  triggering a re-render via `handle_params`.

  Each LiveView should set the `@current_path` assign (e.g. `~p"/projects"`,
  `~p"/agents"`) — INCLUDING the query string of the page's current URL when
  that URL carries page state (`/tasks?status=needs_review`, `?category=…`, …),
  because the URL is REBUILT from it, never from the bare route path: a node
  switch (or a switch back to `"local"`) must not reset the view. `node=<id>`
  is put INTO the existing query string — replacing a previous `node` key,
  keeping every other param verbatim (so an already-encoded value survives
  byte-for-byte) and never emitting a stray `?`/`&&`. A path with no query
  becomes exactly `<path>?node=<id>`, and `"local"` drops the `node` key
  entirely (the bare path when it was the only param).
  """
  def handle_node_selected(socket, node_id) do
    path = socket.assigns[:current_path] || "/"
    {:noreply, Phoenix.LiveView.push_patch(socket, to: put_node_param(path, node_id))}
  end

  # Rebuilds `path` with the `node` query param set to `node_id` (`"local"`
  # REMOVES it), keeping the other pairs verbatim: the query string is spliced
  # as text, never decoded/re-encoded, so an already-encoded value
  # (`q=needs%20review`) survives unchanged. Empty segments (a trailing `?` or
  # a `&&`) are dropped, so the result never carries a stray separator.
  defp put_node_param(path, node_id) do
    {base, pairs} = split_query(path)
    pairs = Enum.reject(pairs, &(query_param_key(&1) == "node"))
    pairs = if node_id == "local", do: pairs, else: pairs ++ ["node=" <> node_id]
    join_query(base, pairs)
  end

  # Splices `params` (raw key/value binaries) into `path`'s query string with
  # the SAME text-splicing rule as `put_node_param/2`: a key already present is
  # REPLACED, every other pair is kept verbatim and empty segments are dropped,
  # so the result never carries a second `?` or a stray separator.
  defp put_query_params(path, []), do: path

  defp put_query_params(path, params) do
    {base, pairs} = split_query(path)
    keys = Enum.map(params, fn {key, _value} -> key end)
    pairs = Enum.reject(pairs, &(query_param_key(&1) in keys))
    added = Enum.map(params, fn {key, value} -> URI.encode_query([{key, value}]) end)
    join_query(base, pairs ++ added)
  end

  # Splits a path into its base and its non-empty query pairs (verbatim).
  defp split_query(path) do
    case String.split(path, "?", parts: 2) do
      [base, query] -> {base, String.split(query, "&", trim: true)}
      [base] -> {base, []}
    end
  end

  defp join_query(base, []), do: base
  defp join_query(base, pairs), do: base <> "?" <> Enum.join(pairs, "&")

  defp query_param_key(pair), do: pair |> String.split("=", parts: 2) |> hd()
end
