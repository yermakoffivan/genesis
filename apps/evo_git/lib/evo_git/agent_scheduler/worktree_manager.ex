defmodule EvoGit.AgentScheduler.WorktreeManager do
  @moduledoc """
  Worktree lifecycle owner for the AgentScheduler.

  Owns the ENTIRE worktree lifecycle so the AgentScheduler GenServer never
  blocks on worktree I/O:

  - Lazy per-repo initialization of the `.genesis/workers` directory (once per
    repo, on first request for that repo).
  - Fresh worktree creation on request from the agent's SESSION
    (`EvoGit.Agent.Session.Setup.bind_worktree/2`). The caller's
    `GenServer.call` waits INDEFINITELY (`@worktree_call_timeout` is
    `:infinity`): a legitimately slow copy (Windows has no CoW and pays a full
    `Copy-Item -Recurse` of a large `node_modules` per worktree) must never be
    aborted by a timeout, because a timed-out call raises only in the CALLER
    while the create keeps running — the caller then crash-retries the SAME
    copy (a positive-feedback spiral). The actual I/O is offloaded to a spawned
    task so this GenServer's message loop stays responsive for `:DOWN`/cleanup
    messages while creation is in flight. Because the caller waits forever,
    that task ALWAYS replies to it exactly once — its result, or
    `{:error, reason}` when the create pipeline raises/throws/exits or dies
    abnormally — so an indefinite wait can never leave a caller blocked on a
    create that is already dead.
  - Bounded admission for create pipelines: requests are queued FIFO and at
    most `max_concurrent_creation/0` (app env
    `:max_concurrent_worktree_creation`, default 4) create tasks run at once.
    A permit is held only for the duration of one create pipeline and is
    always released via the `{:create_finished, ...}` cast, so the queue
    always drains. This bounds CREATE concurrency only — never the number of
    live worktrees/agents — and is deadlock-free: a parent parked in
    `spawn_sub_agents/2` holds its created worktree but no create permit.
  - Process monitoring: every agent's SESSION process is the monitored owner;
    when it exits (for ANY reason — `:normal` completion or crash), its worktree
    is destroyed.
    Cleanup is identical for normal and abnormal exits — there is no reuse
    semantics; every run gets a fresh worktree. An ABNORMAL exit additionally
    SALVAGES the crashed run's dirty work first (`EvoGit.AgentScheduler.Salvage`
    commits it and anchors the commit under `refs/genesis/salvage/<branch>`) and
    retains its sha in memory (newest 64 entries per manager process, lost on
    any restart) for `salvage_for_retry/2` to hand to the crash retry.
    `:normal`/`:shutdown`/`{:shutdown, _}` skip salvage entirely.
  - Deferred cleanup for agents that die while their create task is still in
    flight (the cleanup runs when the create finishes); an agent that dies
    while its create request is still QUEUED is dropped from the admission
    queue instead (no create is started for it).
  - Per-agent serialization of re-create requests: a retry session arriving
    while the previous request is still `:creating` or still `:queued` has its
    request queued in `pending_requests` and re-enters the same admission path
    when the previous request finishes.
  - Crash-restart safety (this GenServer is a one_for_one child of
    `EvoGit.Supervisor` — a crash restarts IT without killing the running
    agent sessions, which keep running in their live worktrees):
    * The destructive per-repo init (rm_rf workers dir + orphaned branch
      cleanup + prune) is gated on a PERSISTENT marker in the app-owned ETS
      table `:evogit_worktree_repos` (created in `EvoGit.Application.start/2`,
      same pattern as `:evogit_cancelling_tasks`). The marker survives
      WorktreeManager restarts — a manager-only restart SKIPS the wipe,
      preserving live agents' worktrees; it dies with the app, so a genuine
      BEAM restart (no live agents) re-runs the full wipe. Reading/writing is
      defensive via `:ets.whereis` (a missing table means "uninitialized").
    * The destructive steps (rm_rf workers base + orphaned `evogit-agent-*`
      branch cleanup) run for the PRIMARY repo only (`primary?` flag, derived
      at the call sites from `spec.repo_id == "primary"`). A WORKSPACE member
      repository may already hold real `evogit-agent-*` task branches, so it
      gets only the non-destructive prune + workers-dir ensure + init marker.
    * On restart, live agents are re-monitored from their scheduler ETS rows
      (`:evogit_sched_meta` worktree + `session_pid`, `:evogit_agent_summary`
      repo_root + task_local_id), so `:DOWN`-driven cleanup keeps working for
      agents whose worktrees predate the crash.

  The AgentScheduler itself never touches worktree I/O.

  ## One agent, one OR MANY worktrees

  An ordinary agent tracks exactly ONE worktree. A WORKSPACE run
  (`docs/workspace-model.md` §3) creates one ordinary git worktree per member
  repository, all on the task's one shared branch name, so the manager tracks
  EVERY one of them for the same agent id.

  Each `agents` entry is therefore `%{worktree_path, repo_root, branch_name,
  base_sha, status, monitor_ref, worktrees}` where `worktrees` is the list of
  every tracked worktree, `%{worktree_path, repo_root, branch_name, base_sha}`
  each, PRIMARY first — and the four scalar keys MIRROR the primary element, so
  salvage, checkpoint and every single-worktree caller keeps its exact
  behaviour. `create_worktree_for_agent/6` registers the primary entry;
  `register_worktrees/3` appends a workspace run's member worktrees. EVERY
  teardown path (`:DOWN`, `salvage_for_retry/2`, deferred cleanup after a create
  finished, the crash-restart rebuild) iterates over ALL of them.

  Teardown is NOT unconditional: `destroy_worktree/3` refuses — with ONE error
  and no reap at all — any path
  `EvoGit.AgentScheduler.WorkspaceWorktree.framework_root?/1` names as part of
  the VCT framework repository (its root, an ancestor of it, or anything under
  `<vct_root>/.genesis` outside the workers directory), and
  `WorktreeRegistry` never tracks such an element in the first place. An
  agent's own `<vct_root>/.genesis/workers/<worker>` worktree is not a framework
  path and is reclaimed as usual.
  """

  use GenServer
  require Logger
  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.Salvage
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.WorkspaceWorktree
  alias EvoGit.AgentScheduler.WorktreeRegistry
  alias EvoGit.AgentScheduler.WorktreeRetry
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.BackgroundJobs

  # How many salvaged crashed-run shas to retain (newest first; the oldest is
  # dropped past this bound). Retention is IN-MEMORY ONLY — it is lost on a
  # WorktreeManager or BEAM restart, in which case the retry falls back to the
  # task base exactly as before salvage existed.
  @salvaged_max_entries 64

  # Grace added on top of the salvage budget for the `salvage_for_retry/2`
  # GenServer call, so the caller's own hard bound is the SALVAGE bound plus a
  # small margin for the manager's message loop.
  @salvage_call_grace_ms 5_000

  # The session's create request must NEVER be aborted by a timeout, so the
  # caller waits forever and the create pipeline is responsible for always
  # replying exactly once (see `run_create/6`): a success, or `{:error, reason}`
  # for a genuine failure — which the caller raises on, so its normal
  # crash-retry logic engages immediately instead of after a wasted hour.
  # A finite timeout would be actively harmful here: it raises in the CALLER
  # only, while the offloaded create keeps grinding and the crash-retry re-runs
  # the same (slow) copy.
  @worktree_call_timeout :infinity

  # Registration is a pure in-memory state append, so it gets a FINITE bound
  # (unlike a create, which must never be aborted): a wedged manager answers
  # `:ok` on timeout and the durable row still carries the worktrees.
  @register_call_timeout 30_000

  # --- Client API ---

  @doc """
  Starts the WorktreeManager GenServer.
  Registers under the module name so callers can use the module as the server name.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns the path to the workers directory for a given repo root.
  """
  @spec workers_dir(String.t()) :: String.t()
  def workers_dir(repo_root), do: Worktrees.workers_dir(repo_root)

  @doc """
  Creates (or recreates) a fresh worktree for an agent and prepares it.

  Called by `EvoGit.Agent.Session.Setup.bind_worktree/2` from the session's ONE
  start task (the session passes its OWN pid as `agent_pid`, so the session — not
  the short-lived task — is the monitored owner, and the task waits while the
  session stays answerable). The call waits indefinitely (creation must never be
  aborted by a timeout); the WorktreeManager offloads the I/O to a spawned task
  and monitors the caller process — if the caller dies for any reason, the
  worktree is reclaimed. The offloaded task always replies exactly once, so the
  caller cannot be left blocked on a create that already failed or died.

  Returns `{:ok, worktree_path}` on success or `{:error, reason}`.
  """
  @spec create_worktree_for_agent(
          pos_integer(),
          String.t(),
          String.t(),
          EvoGit.AgentSpec.t(),
          EvoGit.AgentScheduler.SchedMeta.t(),
          pid()
        ) :: {:ok, String.t()} | {:error, term()}
  def create_worktree_for_agent(agent_id, repo_root, worktree_path, spec, meta, agent_pid) do
    GenServer.call(
      __MODULE__,
      {:create_worktree_for_agent, agent_id, repo_root, worktree_path, spec, meta, agent_pid},
      @worktree_call_timeout
    )
  end

  @doc """
  Registers ADDITIONAL worktrees for an agent that already tracks one — the
  member worktrees of a workspace run, created by
  `EvoGit.AgentScheduler.WorkspaceWorktrees.ensure_all/5` after the primary
  worktree went through `create_worktree_for_agent/6`.

  `worktrees` is a list of `%{worktree_path, repo_root, branch_name, base_sha}`
  maps (or `{worktree_path, repo_root, branch_name[, base_sha]}` tuples). They
  are APPENDED to the agent's entry, which keeps its `:status`, its monitor and
  its primary mirror; the primary worktree of a workspace run is the one
  `create_worktree_for_agent/6` registered. A path already tracked for this
  agent is not added twice, so a retried registration cannot double-destroy.

  An absent entry (a manager restart that lost the registration while the agent
  kept running) is created with `status: :live` and NO monitor — the worktrees
  are then still torn down by the normal paths, exactly like a rebuilt entry.

  `owner_pid` is the process whose death reclaims these worktrees (the agent's
  SESSION, on the workspace setup path). When the agent's entry has no monitor
  yet, one is established on `owner_pid` — mirroring `accept_request/8` — so
  the entry's worktrees are torn down when it exits. A `nil`/already-monitored
  entry is left exactly as it was.

  `opts[:keep_on_exit]` (default `false`) marks the entry as KEPT on a NORMAL
  owner exit: the registration is dropped (monitor + entry) WITHOUT touching the
  worktrees, which is what a WORKSPACE run needs — its member worktrees and the
  one shared branch on them ARE the deliverable the report names, so a completed
  run must leave them in place. An ABNORMAL exit (crash, kill, shutdown) is
  reclaimed exactly as before, and the default keeps every ordinary run's
  teardown byte-identical.

  Answers `:ok`; a manager restart/timeout answers `:ok` as well (the worktrees
  exist on disk either way and the durable row carries them for the next
  rebuild), so registration can never wedge or crash the caller.
  """
  @spec register_worktrees(pos_integer(), [map() | tuple()], pid() | nil, keyword()) :: :ok
  def register_worktrees(agent_id, worktrees, owner_pid \\ nil, opts \\ [])

  def register_worktrees(agent_id, worktrees, owner_pid, opts)
      when is_integer(agent_id) and is_list(worktrees) do
    GenServer.call(
      __MODULE__,
      {:register_worktrees, agent_id, worktrees, owner_pid, opts},
      @register_call_timeout
    )
  catch
    :exit, _reason -> :ok
  end

  def register_worktrees(_agent_id, _worktrees, _owner_pid, _opts), do: :ok

  @doc """
  The agent id of the LIVE registration flagged `keep_on_exit: true` that owns
  `worktree_path`, or `{:ok, nil}` when no such registration exists.

  A KEPT registration is a workspace run's deliverable: its member worktrees and
  the one shared branch on them are what the run's report names, so a create
  pipeline must never destroy such a path while the registration still stands.
  This is an ADVISORY read for that guard — disk evidence (the worker dir /
  branch task number) stays authoritative, because `release_live_agent/5` DROPS
  the entry on a normal kept exit and the registry is empty after a restart.

  TOTAL by construction: a downed or wedged manager is caught exactly like
  `register_worktrees/4` and answered `{:ok, nil}`, so a create is never wedged.
  """
  @spec kept_registration_owner(String.t()) :: {:ok, pos_integer() | nil}
  def kept_registration_owner(worktree_path)
      when is_binary(worktree_path) and worktree_path != "" do
    GenServer.call(__MODULE__, {:kept_registration_owner, worktree_path}, @register_call_timeout)
  catch
    :exit, _reason -> {:ok, nil}
  end

  def kept_registration_owner(_worktree_path), do: {:ok, nil}

  @doc """
  Salvages (and reclaims) a crashed agent's worktree and answers the sha of the
  preserved state, so a crash retry can base its fresh worktree on it.

  Called by `EvoGit.AgentScheduler.Lifecycle` BEFORE re-dispatching a crashed
  one-shot agent. Three outcomes:

    * a NON-abnormal reason (`:normal`, `:shutdown`, `{:shutdown, _}`) — answers
      `{:ok, nil}` immediately; no salvage, nothing retained.
    * the agent is still registered `:live` — salvages NOW (committing the
      crashed run's dirty state and anchoring it under
      `refs/genesis/salvage/<branch>`), then destroys/reclaims the worktree and
      drops the registration + monitor, so the later `:DOWN` for that monitor
      ref is stale and ignored. Deterministic when the scheduler asks BEFORE
      its own `:DOWN` handling.
    * the agent was already reclaimed by its `:DOWN` — answers the sha retained
      by that handling (and drops the entry).

  Always `{:ok, sha | nil}`: a call timeout/exit (a downed or wedged manager) is
  caught and answered `{:ok, nil}`, so crash handling is never wedged or crashed
  by a worktree problem.
  """
  @spec salvage_for_retry(pos_integer(), term()) :: {:ok, String.t() | nil}
  def salvage_for_retry(agent_id, reason) do
    if Salvage.abnormal_exit?(reason) do
      timeout = Salvage.timeout_ms() + @salvage_call_grace_ms

      try do
        GenServer.call(__MODULE__, {:salvage_for_retry, agent_id, reason}, timeout)
      catch
        :exit, _reason -> {:ok, nil}
      end
    else
      {:ok, nil}
    end
  end

  @doc """
  Commits the agent's CURRENT worktree state and anchors it for a TASK-LEVEL
  PAUSE, without reclaiming anything.

  This is the sibling of `salvage_for_retry/2` WITHOUT its
  `Salvage.abnormal_exit?/1` gate: a pause is a CLEAN exit, so it must checkpoint
  too. The commit is anchored under `refs/genesis/salvage/<branch>` (reusing
  `EvoGit.AgentScheduler.Salvage.salvage/3` with the agent's `:branch_name`)
  because reclaim deletes the agent branch right after the session stops, and an
  unanchored commit would be unreachable — i.e. lost — exactly when the resume
  needs it.

  Answers:

    * `{:ok, %{commit: sha, branch: branch_name}}` — the worktree checkpoint
      commit. A CLEAN tree still yields its current HEAD sha (`:base_sha` is
      deliberately NOT passed), so the resume base is always well defined;
    * `{:ok, nil}` — nothing to checkpoint: the agent has no registered worktree
      (repo-less, or a create still queued/in flight), it was already reclaimed,
      the salvage failed, or the manager is down/wedged.

  TOTAL by construction: never raises, never wedges the caller (the salvage
  budget plus a small message-loop grace, answered `{:ok, nil}` on a call
  timeout/exit), and NEVER reclaims the worktree — the session still owns it.
  """
  @spec checkpoint_for_pause(pos_integer()) ::
          {:ok, %{commit: String.t(), branch: String.t() | nil}} | {:ok, nil}
  def checkpoint_for_pause(agent_id) when is_integer(agent_id) do
    timeout = Salvage.timeout_ms() + @salvage_call_grace_ms

    try do
      GenServer.call(__MODULE__, {:checkpoint_for_pause, agent_id}, timeout)
    catch
      :exit, _reason -> {:ok, nil}
    end
  end

  def checkpoint_for_pause(_agent_id), do: {:ok, nil}

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    state = %{
      # agent_id => %{worktree_path, repo_root, branch_name, status, monitor_ref}
      # where status is :queued (waiting for a create permit), :creating (create
      # pipeline running), or :live (worktree ready for the running agent)
      agents: %{},
      # monitor ref => agent_id
      monitors: %{},
      # agents that died while their create was still in flight
      pending_cleanup: MapSet.new(),
      # agent_id => {from, request_params} — re-create request that arrived
      # while the previous create was still in flight or still queued
      pending_requests: %{},
      # number of create pipelines currently running (permits in use)
      creating_count: 0,
      # monitor ref => {agent_id, from} for the offloaded create TASKS. Kept
      # separately from `monitors` (which maps agent-process monitors) so an
      # abnormal task death that bypasses the task's own try/rescue/catch still
      # replies to the caller and releases its permit (see
      # `handle_create_task_down/4`).
      create_monitors: %{},
      # FIFO admission queue of {agent_id, repo_root, worktree_path, spec,
      # meta, agent_pid, from} — bounded by max_concurrent_creation/0
      admission_queue: :queue.new(),
      # agent_id => {seq, sha} — the commit salvaged from an ABNORMAL agent
      # death, retained until the crash retry consumes it (`salvage_for_retry/2`)
      # or the bound drops it. IN-MEMORY ONLY (lost on a manager/BEAM restart).
      salvaged: %{},
      # monotonic insertion counter for `salvaged` (oldest-first eviction)
      salvaged_seq: 0
    }

    # Crash-restart path: this GenServer restarts WITHOUT killing the running
    # agent sessions. Re-monitor the live agents (worktree already created before
    # the crash) from their scheduler ETS rows so :DOWN-driven cleanup keeps
    # working. Tolerant — missing/stale rows are skipped, never crashes init.
    {:ok, rebuild_monitors(state)}
  end

  @impl true
  def handle_call(
        {:create_worktree_for_agent, agent_id, repo_root, worktree_path, spec, meta, agent_pid},
        from,
        state
      ) do
    case Map.get(state.agents, agent_id) do
      %{status: status} when status in [:creating, :queued] ->
        # Previous create still in flight OR still waiting for a create permit
        # in the admission queue (retry-after-crash-during-setup race). Defer
        # this request — it is started when the previous request finishes (the
        # {:create_finished, ...} cast), through the SAME admission queue.
        pending_requests =
          Map.put(
            state.pending_requests,
            agent_id,
            {from, {agent_id, repo_root, worktree_path, spec, meta, agent_pid}}
          )

        {:noreply, %{state | pending_requests: pending_requests}}

      %{status: :live, monitor_ref: old_ref} ->
        # Worktree live but the old agent's :DOWN hasn't been processed yet
        # (retry-after-crash race). Drop the stale monitor; the new create
        # task's destroy-before-create handles the old worktree.
        demonitor(old_ref)
        state = %{state | monitors: Map.delete(state.monitors, old_ref)}

        state =
          maybe_init_repo(state, repo_root, spec.repo_id == "primary")

        state =
          accept_request(state, agent_id, repo_root, worktree_path, spec, meta, agent_pid, from)

        {:noreply, state}

      nil ->
        state =
          maybe_init_repo(state, repo_root, spec.repo_id == "primary")

        state =
          accept_request(state, agent_id, repo_root, worktree_path, spec, meta, agent_pid, from)

        {:noreply, state}
    end
  end

  # APPENDS a workspace run's member worktrees to an agent's entry (or creates
  # the entry when a manager restart lost it while the agent kept running).
  # `WorktreeRegistry.register/3` is the PURE transform: it keeps the entry's
  # status/monitor and its primary mirror, and never tracks a path twice.
  # An entry that carries NO monitor yet gets one on `owner_pid`, so the agent's
  # death tears down every member worktree through the ordinary `:DOWN` path.
  def handle_call({:register_worktrees, agent_id, worktrees, owner_pid, opts}, _from, state) do
    {:reply, :ok, register_agent_worktrees(state, agent_id, worktrees, owner_pid, opts)}
  end

  def handle_call({:kept_registration_owner, worktree_path}, _from, state) do
    {:reply, {:ok, kept_registration_owner(state.agents, worktree_path)}, state}
  end

  # Salvages the crashed run's work NOW (the scheduler asked before its own
  # `:DOWN` handling reached us), reclaims the worktree exactly as the `:DOWN`
  # path would, and answers the preserved sha. Dropping the registration +
  # monitor makes the later `:DOWN` for that ref stale, so reclaim never runs
  # twice.
  def handle_call({:salvage_for_retry, agent_id, reason}, _from, state) do
    case Map.get(state.agents, agent_id) do
      %{status: :live, monitor_ref: ref} = info ->
        state = retain_salvage(state, agent_id, info, reason)
        {sha, state} = pop_salvaged(state, agent_id)
        state = reclaim_live_agent(state, agent_id, ref, info)
        {:reply, {:ok, sha}, state}

      nil ->
        # Already reclaimed by its `:DOWN` — answer what that handling retained.
        {sha, state} = pop_salvaged(state, agent_id)
        {:reply, {:ok, sha}, state}

      _other_status ->
        # Still queued/creating: no live worktree exists yet, so there is
        # nothing to salvage. The create pipeline owns its eventual cleanup.
        {:reply, {:ok, nil}, state}
    end
  end

  # Checkpoints the agent's CURRENT worktree for a TASK-LEVEL PAUSE without
  # reclaiming anything (the session still owns the worktree). Unlike
  # `:salvage_for_retry` there is no abnormal-exit gate: a pause is a CLEAN
  # exit that must checkpoint too. `:base_sha` is deliberately NOT passed, so a
  # clean tree still yields its current HEAD sha and the resume base is always
  # well defined; the commit is anchored under `refs/genesis/salvage/<branch>`
  # by `Salvage` because the reclaim that follows the pause session's stop
  # deletes the agent branch.
  def handle_call({:checkpoint_for_pause, agent_id}, _from, state) do
    case Map.get(state.agents, agent_id) do
      %{status: :live} = info ->
        case Salvage.salvage(
               info.worktree_path,
               info.repo_root,
               branch_name: info.branch_name
             ) do
          {:ok, sha} when is_binary(sha) ->
            {:reply, {:ok, %{commit: sha, branch: info.branch_name}}, state}

          _nothing_to_checkpoint_or_error ->
            {:reply, {:ok, nil}, state}
        end

      _no_live_worktree ->
        # Repo-less agent, or a worktree still queued/creating, or already
        # reclaimed — there is nothing to checkpoint and nothing to reclaim.
        {:reply, {:ok, nil}, state}
    end
  end

  @impl true
  def handle_cast({:create_finished, agent_id}, state) do
    case Map.get(state.agents, agent_id) do
      %{status: :creating} = agent_info ->
        # The create pipeline finished — release its permit (clamped at 0 in
        # case of an unexpected double cast).
        state = %{state | creating_count: max(state.creating_count - 1, 0)}

        state =
          cond do
            MapSet.member?(state.pending_cleanup, agent_id) ->
              # The agent died while its create was in flight — its worktrees
              # are now settled (the task has finished), so clean them up
              # inline (EVERY tracked worktree of a workspace run).
              destroy_tracked_worktrees(agent_info)

              demonitor(agent_info.monitor_ref)

              state = %{
                state
                | agents: Map.delete(state.agents, agent_id),
                  monitors: Map.delete(state.monitors, agent_info.monitor_ref),
                  pending_cleanup: MapSet.delete(state.pending_cleanup, agent_id)
              }

              maybe_start_pending_request(state, agent_id)

            Map.has_key?(state.pending_requests, agent_id) ->
              # The previous agent died while its create was in flight and a
              # re-create request is queued. Drop the stale monitor (flushes
              # any queued :DOWN for the dead agent) and start the pending
              # create — its destroy-before-create cleans the just-created
              # worktree.
              demonitor(agent_info.monitor_ref)
              state = %{state | monitors: Map.delete(state.monitors, agent_info.monitor_ref)}
              maybe_start_pending_request(state, agent_id)

            true ->
              # Create finished normally — the worktree is live for the
              # running agent.
              %{state | agents: Map.put(state.agents, agent_id, %{agent_info | status: :live})}
          end

        # A permit just freed — admit the next queued request(s).
        {:noreply, admit_next(state)}

      _ ->
        # Stale task (WorktreeManager restarted, agent already cleaned up, or a
        # duplicate cast for a non-:creating agent) — ignore, no count change.
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    # Two DISJOINT monitor sets produce :DOWN here: the offloaded CREATE TASKS
    # (`create_monitors`) and the monitored AGENT processes (`monitors`).
    case Map.pop(state.create_monitors, ref) do
      {{agent_id, from}, create_monitors} ->
        handle_create_task_down(
          %{state | create_monitors: create_monitors},
          agent_id,
          from,
          reason
        )

      {nil, _} ->
        handle_agent_process_down(ref, reason, state)
    end
  end

  # The offloaded create TASK's process exited. `run_create/6`'s try/rescue/catch
  # already replied on every trappable path AND fired the permit-release cast, so
  # an entry still in `:creating` means the task died WITHOUT reporting (an
  # untrappable kill, or an exit signal from a process it was linked to). Since
  # the caller's `GenServer.call` now waits `:infinity`, that caller must be
  # replied an error here — and the permit released through the SAME
  # `{:create_finished, ...}` path so the admission queue keeps draining.
  # (`:live`/absent means the task's reply + cast were processed BEFORE this
  # DOWN: signals from one process are ordered, so the DOWN always arrives last.)
  defp handle_create_task_down(state, agent_id, from, reason) do
    case Map.get(state.agents, agent_id) do
      %{status: :creating} ->
        Logger.error(
          "WorktreeManager: create task for agent #{agent_id} died without reporting " <>
            "(#{inspect(reason)}) — replying an error and releasing its permit"
        )

        GenServer.reply(
          from,
          {:error, {:worktree_create_failed, "worktree create task died: #{inspect(reason)}"}}
        )

        GenServer.cast(__MODULE__, {:create_finished, agent_id})

        {:noreply, state}

      _ ->
        # The create task reported back normally before exiting.
        {:noreply, state}
    end
  end

  # A monitored AGENT process exited (`:normal` completion or crash). Reclaim is
  # identical for both — every run gets a fresh worktree — but an ABNORMAL death
  # first tries to SALVAGE the crashed run's dirty work (see
  # `EvoGit.AgentScheduler.Salvage`) and retains the resulting sha for the crash
  # retry. `:normal`/`:shutdown`/`{:shutdown, _}` behaves exactly as before.
  defp handle_agent_process_down(ref, reason, state) do
    case Map.get(state.monitors, ref) do
      nil ->
        # Stale DOWN (monitor already demonitored/flushed)
        {:noreply, state}

      agent_id ->
        case Map.get(state.agents, agent_id) do
          %{status: :creating, monitor_ref: ^ref} ->
            # Agent died while its create was still in flight — defer the
            # cleanup until the create task finishes.
            {:noreply, %{state | pending_cleanup: MapSet.put(state.pending_cleanup, agent_id)}}

          %{status: :queued, monitor_ref: ^ref} ->
            # Agent died while its request was still waiting in the admission
            # queue — drop it from the queue (no create is started for it),
            # drop the monitor, and remove the registration. No permit to
            # release (none was held), so creating_count is untouched.
            queue =
              :queue.filter(
                fn {queued_id, _, _, _, _, _, _} -> queued_id != agent_id end,
                state.admission_queue
              )

            Process.demonitor(ref, [:flush])

            {:noreply,
             %{
               state
               | agents: Map.delete(state.agents, agent_id),
                 monitors: Map.delete(state.monitors, ref),
                 admission_queue: queue
             }}

          %{status: :live, monitor_ref: ^ref} = info ->
            # Agent exited. An ABNORMAL death first salvages the crashed run's
            # dirty work and retains its sha for the crash retry; either way the
            # worktree is then destroyed and the registration dropped — EXCEPT a
            # workspace registration kept on a normal exit (see
            # `release_live_agent/5`).
            state = retain_salvage(state, agent_id, info, reason)
            state = release_live_agent(state, agent_id, ref, info, reason)

            {:noreply, state}

          _ ->
            # Stale DOWN for a replaced registration
            {:noreply, state}
        end
    end
  end

  # --- Private Helpers ---

  # The `{:register_worktrees, ...}` state update: append first, then make sure
  # the resulting entry is MONITORED by the owner process (when one is given and
  # the entry has no monitor yet), so teardown-on-exit is the ordinary `:DOWN`
  # path rather than a special case. `opts[:keep_on_exit]` marks the entry as
  # KEPT on a NORMAL owner exit (see `register_worktrees/4`). `:ok` on every
  # input shape.
  defp register_agent_worktrees(state, agent_id, worktrees, owner_pid, opts) do
    agents = WorktreeRegistry.register(state.agents, agent_id, worktrees)
    state = %{state | agents: agents}

    case {Map.get(agents, agent_id), owner_pid} do
      {%{monitor_ref: ref}, _owner} when is_reference(ref) ->
        mark_keep_on_exit(state, agent_id, opts)

      {%{} = info, owner} when is_pid(owner) ->
        ref = Process.monitor(owner)
        info = Map.put(info, :monitor_ref, ref)

        %{
          state
          | agents: Map.put(agents, agent_id, info),
            monitors: Map.put(state.monitors, ref, agent_id)
        }
        |> mark_keep_on_exit(agent_id, opts)

      {_absent_or_ownerless, _owner} ->
        mark_keep_on_exit(state, agent_id, opts)
    end
  end

  # Flags an entry as kept on a NORMAL owner exit. A `false`/absent option
  # changes nothing, so every ordinary registration keeps its exact entry shape.
  defp mark_keep_on_exit(state, _agent_id, opts) when not is_list(opts), do: state

  defp mark_keep_on_exit(state, agent_id, opts) do
    if Keyword.get(opts, :keep_on_exit, false) == true do
      agents =
        Map.update(state.agents, agent_id, %{}, &Map.put(&1, :keep_on_exit, true))

      %{state | agents: agents}
    else
      state
    end
  end

  # An owner exited. A WORKSPACE registration marked `keep_on_exit` that ended
  # NORMALLY is DROPPED, never destroyed: its member worktrees and the one
  # shared branch on them are the deliverable the task report names, so a
  # completed run leaves them in place (the next run of the same task-scoped
  # path destroys them as leftovers). Any abnormal exit — and every ordinary
  # registration — reclaims exactly as before.
  defp release_live_agent(state, agent_id, ref, info, reason) do
    if keep_on_exit?(info) and not Salvage.abnormal_exit?(reason) do
      demonitor(ref)

      %{
        state
        | agents: Map.delete(state.agents, agent_id),
          monitors: Map.delete(state.monitors, ref)
      }
    else
      reclaim_live_agent(state, agent_id, ref, info)
    end
  end

  defp keep_on_exit?(info) when is_map(info), do: Map.get(info, :keep_on_exit) == true
  defp keep_on_exit?(_info), do: false

  # The `{:kept_registration_owner, path}` state read: the FIRST agent id whose
  # entry is LIVE, flagged `keep_on_exit: true`, and tracks `path`. An entry
  # without a `:status` (a hand-built/legacy row) is read as `:live`; every
  # other shape answers `nil` (no kept registration).
  defp kept_registration_owner(agents, worktree_path) when is_map(agents) do
    Enum.find_value(agents, fn {agent_id, info} ->
      if keep_on_exit?(info) and live_registration?(info) and tracks_path?(info, worktree_path) do
        agent_id
      end
    end)
  end

  defp kept_registration_owner(_agents, _worktree_path), do: nil

  # Reached only after `keep_on_exit?/1` proved the entry is a map.
  defp live_registration?(info), do: Map.get(info, :status, :live) == :live

  defp tracks_path?(info, worktree_path) do
    Enum.any?(WorktreeRegistry.all(info), &(&1.worktree_path == worktree_path))
  end

  # Destroys a live agent's worktree and drops its registration + monitor.
  # Shared by the `:DOWN` path and `salvage_for_retry/2` so reclaim is identical
  # wherever it is driven from.
  defp reclaim_live_agent(state, agent_id, ref, info) do
    destroy_tracked_worktrees(info)
    demonitor(ref)

    %{
      state
      | agents: Map.delete(state.agents, agent_id),
        monitors: Map.delete(state.monitors, ref)
    }
  end

  # Best-effort salvage of a crashed run's worktree. Only ABNORMAL exits are
  # salvaged; a failure is logged at warning and the caller reclaims EXACTLY as
  # before (salvage must never block or break reclaim).
  defp retain_salvage(state, agent_id, info, reason) do
    if Salvage.abnormal_exit?(reason) do
      opts = [base_sha: Map.get(info, :base_sha), branch_name: info.branch_name]

      case Salvage.salvage(info.worktree_path, info.repo_root, opts) do
        {:ok, sha} when is_binary(sha) ->
          put_salvaged(state, agent_id, sha)

        {:ok, nil} ->
          state

        {:error, why} ->
          Logger.warning("WorktreeManager: salvage for agent #{agent_id} failed: #{inspect(why)}")

          state
      end
    else
      state
    end
  end

  # Retains a salvaged sha for `agent_id`, evicting the OLDEST entry past the
  # bound. In-memory only.
  defp put_salvaged(state, agent_id, sha) do
    seq = state.salvaged_seq + 1
    salvaged = Map.put(state.salvaged, agent_id, {seq, sha})

    salvaged =
      if map_size(salvaged) <= @salvaged_max_entries do
        salvaged
      else
        {oldest_id, _entry} = Enum.min_by(salvaged, fn {_id, {s, _sha}} -> s end)
        Map.delete(salvaged, oldest_id)
      end

    %{state | salvaged: salvaged, salvaged_seq: seq}
  end

  # Consumes the retained sha for `agent_id` (one crash retry per salvage).
  defp pop_salvaged(state, agent_id) do
    case Map.pop(state.salvaged, agent_id) do
      {nil, _salvaged} -> {nil, state}
      {{_seq, sha}, salvaged} -> {sha, %{state | salvaged: salvaged}}
    end
  end

  # The sha the agent's worktree was based on, read from its spec. A missing
  # `phylo_node` (repo-less shapes) yields `nil`.
  defp meta_base_sha(meta) do
    case meta do
      %{spec: %{phylo_node: %{current_commit: sha}}} when is_binary(sha) -> sha
      _other -> nil
    end
  end

  # Initializes the workers directory for a repo the first time it is
  # requested after the app started. The destructive wipe (rm_rf the whole
  # workers dir + orphaned branch cleanup + prune) is gated on a PERSISTENT
  # marker in the app-owned ETS table `:evogit_worktree_repos`:
  #
  # - Marker present → the wipe already ran for this repo. This is the
  #   WorktreeManager-only restart case: agents whose worktrees were created
  #   before the crash are STILL RUNNING, so re-wiping would delete their live
  #   worktrees and branches (the production crash cascade). Skip the wipe;
  #   only ensure the workers dir exists (git worktree add needs the parent)
  #   via the tolerant `WorktreeRetry.mkdir_p_retry/2`.
  # - Marker absent → full wipe (no worktrees for this repo can exist yet —
  #   either the app just started and no create has ever run, or the BEAM
  #   restarted, in which case all agents are dead). Then record the marker.
  # - Table missing entirely (`:ets.whereis` → `:undefined`, e.g. tests that
  #   do not start the app) → treated as marker absent → full wipe, mirroring
  #   the `:evogit_cancelling_tasks` defensive pattern.
  #
  # `primary?` scopes the DESTRUCTIVE steps to the primary repo: a WORKSPACE
  # member repository may hold REAL task work (`evogit-agent-*` branches + live
  # worktrees from previous runs), so its lazy init must never rm_rf the
  # workers base nor delete orphaned agent branches. The non-destructive
  # `Git.prune_worktrees` (admin metadata only), the loud workers-dir ensure,
  # and the per-repo init marker run for EVERY repo — lazy init + the
  # marker-gated skip path are needed for primary and member repos alike.
  defp maybe_init_repo(state, repo_root, primary?) do
    worker_base = workers_dir(repo_root)

    if worktree_repo_initialized?(repo_root) do
      Logger.debug(
        "WorktreeManager: Repo #{repo_root} already initialized " <>
          "(persistent marker) — skipping destructive wipe"
      )

      ensure_workers_dir(worker_base)
    else
      Logger.info("WorktreeManager: Initializing worktree directory at #{worker_base}")

      if primary? do
        # Use non-bang variant — when the scheduler crashes and restarts while
        # agents from the previous instance are still running, the workers
        # directory may be in use and rm_rf can fail with :eexist (or other
        # errors). Log a warning and continue — mkdir_p on the next line is a
        # no-op since the directory already exists. Transient failures
        # (Windows file locking, anti-virus scans) are retried first.
        case WorktreeRetry.rm_rf_retry(worker_base) do
          {:ok, _} ->
            :ok

          {:error, reason, path} ->
            Logger.warning(
              "WorktreeManager: Could not remove worker directory #{worker_base}: " <>
                "#{inspect(reason)} at #{path} — continuing with existing directory"
            )
        end

        # Clean up orphaned evogit-agent branches from previous runs — PRIMARY
        # repos only: a workspace member may carry real task branches.
        clean_orphaned_branches(repo_root)
      end

      WorktreeRetry.retry_on_transient(fn -> Git.prune_worktrees(repo_root) end)

      # Loud on exhaustion: raise exactly like File.mkdir_p!/1 does —
      # same File.Error struct and fields (reason, action, path). Note
      # File.mkdir_p/1 returns 2-tuples {:error, reason}, so the original
      # path is used in the raise, mirroring mkdir_p!.
      case WorktreeRetry.mkdir_p_retry(worker_base) do
        :ok ->
          :ok

        {:error, reason} ->
          raise File.Error,
            reason: reason,
            action: "make directory (with -p)",
            path: worker_base
      end

      mark_worktree_repo_initialized(repo_root)
    end

    state
  end

  # Ensures the workers dir exists for an already-initialized repo
  # (WorktreeManager-only restart). Tolerant: a failure is logged — the
  # create request itself will fail loudly if the parent dir cannot be
  # created; NOT caching success means the next request retries mkdir_p.
  defp ensure_workers_dir(worker_base) do
    case WorktreeRetry.mkdir_p_retry(worker_base) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "WorktreeManager: Could not create worker directory #{worker_base}: " <>
            "#{inspect(reason)}"
        )
    end
  end

  # Returns true when the destructive per-repo init has already run for this
  # repo (persistent marker present). Defensive against a missing table — the
  # app creates `:evogit_worktree_repos` in Application.start/2; tests create
  # it in setup (same pattern as the `:evogit_cancelling_tasks` reads).
  defp worktree_repo_initialized?(repo_root) do
    case :ets.whereis(:evogit_worktree_repos) do
      :undefined -> false
      _tid -> :ets.member(:evogit_worktree_repos, repo_root)
    end
  end

  # Records the persistent per-repo init marker (repo_root => init timestamp).
  defp mark_worktree_repo_initialized(repo_root) do
    case :ets.whereis(:evogit_worktree_repos) do
      :undefined -> :ok
      _tid -> :ets.insert(:evogit_worktree_repos, {repo_root, System.system_time(:second)})
    end

    :ok
  end

  # Accepts a create request: registers the agent (monitor + agents/monitors
  # maps) in the QUEUED state, pushes it onto the FIFO admission queue, then
  # drains the queue. The reply is deferred until the create pipeline actually
  # runs (bounded admissibility only DELAYS the reply, never drops it). On a
  # missing agent-state row the caller is replied an error and NOTHING is
  # registered.
  defp accept_request(state, agent_id, repo_root, worktree_path, spec, meta, agent_pid, from) do
    case Store.get_agent_state(agent_id) do
      {:ok, agent_state} ->
        branch_name = Worktrees.branch_for(meta, agent_state.task_local_id, spec)
        ref = Process.monitor(agent_pid)

        state = %{
          state
          | agents:
              Map.put(
                state.agents,
                agent_id,
                WorktreeRegistry.put(
                  %{status: :queued, monitor_ref: ref},
                  [
                    WorktreeRegistry.worktree(
                      worktree_path,
                      repo_root,
                      branch_name,
                      meta_base_sha(meta)
                    )
                  ]
                )
              ),
            monitors: Map.put(state.monitors, ref, agent_id),
            admission_queue:
              :queue.in(
                {agent_id, repo_root, worktree_path, spec, meta, agent_pid, from},
                state.admission_queue
              )
        }

        admit_next(state)

      :error ->
        GenServer.reply(from, {:error, {:agent_state_missing, agent_id}})
        state
    end
  end

  # Drains the admission queue: while a create permit is free and the queue is
  # non-empty, admit the next request and start its offloaded create task. The
  # cap is read at ADMISSION time. Called at accept time and after every
  # permit release, so the queue always drains (each pipeline terminates and
  # fires its {:create_finished, ...} cast).
  defp admit_next(state) do
    if state.creating_count < max_concurrent_creation() do
      case :queue.out(state.admission_queue) do
        {{:value, request}, queue} ->
          start_create(%{state | admission_queue: queue}, request)

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  # Starts the offloaded create task for an admitted request. The agent's entry
  # is flipped :queued -> :creating (SAME monitor_ref — never re-monitored) and
  # the running-create count is incremented; the task is monitored and the permit
  # is released by the {:create_finished, ...} cast the task fires via try/after
  # (so the permit is freed even when the create fun raises/throws/exits).
  # Defensively skips a request whose agent is no longer registered/queued,
  # replying so the caller never blocks.
  defp start_create(state, {agent_id, repo_root, worktree_path, spec, meta, _agent_pid, from}) do
    case Map.get(state.agents, agent_id) do
      %{status: :queued} = agent_info ->
        state = %{
          state
          | agents: Map.put(state.agents, agent_id, %{agent_info | status: :creating}),
            creating_count: state.creating_count + 1
        }

        {:ok, task_pid} =
          Task.start(fn ->
            run_create(agent_id, repo_root, worktree_path, spec, meta, from)
          end)

        # Monitor the offloaded create task: an abnormal death that bypasses
        # `run_create/6`'s own try/rescue/catch (an untrappable kill, an exit
        # signal from a process it is linked to) still produces a reply and
        # releases the permit — the caller's `GenServer.call` waits `:infinity`,
        # so it must never be left blocked with a dead create behind it. The
        # entry is dropped by the task's `:DOWN` (every task dies eventually),
        # so the map cannot leak.
        ref = Process.monitor(task_pid)

        %{state | create_monitors: Map.put(state.create_monitors, ref, {agent_id, from})}

      _ ->
        # The agent is no longer queued (it died and was reaped, or the
        # registration was replaced). Reply so the caller never blocks, then
        # keep draining — no permit was consumed.
        GenServer.reply(
          from,
          {:error,
           {:worktree_create_failed,
            "create request skipped: agent #{agent_id} is no longer queued"}}
        )

        admit_next(state)
    end
  end

  # Runs ONE admitted create pipeline inside the offloaded task and replies to
  # the blocked caller EXACTLY once. The caller's `GenServer.call` waits
  # `:infinity`, so a raise/throw/exit escaping the create fun must never skip
  # the reply (that would wedge the caller forever) — it is caught here and
  # reported as `{:error, reason}`, which the calling session raises on so its
  # normal crash-retry logic engages right away. Errors are NOT swallowed: the
  # reason is logged AND handed to the caller.
  # `Worktrees.prepare_new_worktree/5` never raises itself, but it calls
  # `Worktrees.run_init_script/3` inside its `with` body with no try/rescue, so
  # an init-script raise reaches this boundary.
  # The `after` block keeps the permit-release semantics intact: the
  # `{:create_finished, agent_id}` cast fires on EVERY path (success, raise,
  # throw, exit), so the admission queue always drains.
  defp run_create(agent_id, repo_root, worktree_path, spec, meta, from) do
    try do
      GenServer.reply(from, create_fun().(agent_id, repo_root, worktree_path, spec, meta))
    rescue
      error ->
        report_create_failure(
          from,
          agent_id,
          "raised: " <> Exception.format(:error, error, __STACKTRACE__)
        )
    catch
      :throw, value ->
        report_create_failure(from, agent_id, "threw: #{inspect(value)}")

      :exit, value ->
        report_create_failure(from, agent_id, "exited: #{inspect(value)}")
    after
      GenServer.cast(__MODULE__, {:create_finished, agent_id})
    end
  end

  # Logs a create-pipeline failure that was caught rather than reported by the
  # create fun itself, and replies it to the blocked caller.
  defp report_create_failure(from, agent_id, description) do
    Logger.error("WorktreeManager: create pipeline for agent #{agent_id} #{description}")

    GenServer.reply(
      from,
      {:error, {:worktree_create_failed, "worktree create #{description}"}}
    )
  end

  # Max number of create pipelines running at once. This work is I/O-bound
  # (git + a full-tree copy), not CPU-bound — 4 keeps the disk pipeline busy
  # without thrashing the NVMe/disk with dozens of parallel full-tree copies.
  # Read at ADMISSION time so a test can change the cap without restarting.
  defp max_concurrent_creation do
    Application.get_env(:evo_git, :max_concurrent_worktree_creation, 4)
  end

  # The create pipeline fun, indirected through an app-env test seam so a test
  # can substitute a blocking probe. Read when the create task starts; the `||`
  # form makes an explicit `nil` fall back to the real implementation too.
  defp create_fun do
    Application.get_env(:evo_git, :worktree_create_fun) ||
      (&EvoGit.AgentScheduler.Worktrees.prepare_new_worktree/5)
  end

  # Starts a queued re-create request for an agent, if one exists. The stashed
  # request is fed through the SAME accept/admission path (never bypassing the
  # cap).
  defp maybe_start_pending_request(state, agent_id) do
    case Map.pop(state.pending_requests, agent_id) do
      {nil, _} ->
        state

      {{from, {agent_id, repo_root, worktree_path, spec, meta, agent_pid}}, pending_requests} ->
        state = %{state | pending_requests: pending_requests}

        accept_request(state, agent_id, repo_root, worktree_path, spec, meta, agent_pid, from)
    end
  end

  # Destroys a worktree: rm_rf the directory, prune the worktree registry,
  # then delete the branch. Order matters — git refuses to delete a branch
  # that is checked out in another worktree. Idempotent and non-crashing
  # (runs in the WorktreeManager GenServer process). Transient failures
  # (Windows file locking, anti-virus scans) are retried via WorktreeRetry;
  # the retry budget is kept small (4 attempts, at most 350ms of sleeping).
  #
  # Main-HEAD-leak safety: `Git.prune_worktrees` runs ONLY after the dir is
  # actually gone. A dir that survives rm_rf WITH its `.git` file +
  # registration is a SAFE registered worktree; pruning it away would turn it
  # into a PLAIN unregistered dir — the main-HEAD leak precondition. So on
  # rm_rf failure we log at ERROR level and skip BOTH the prune and the branch
  # delete, keeping the dir+registration pair consistent for a later
  # create/cleanup to rm_rf properly.
  #
  # FRAMEWORK-PATH GUARD: a path the VCT framework repository itself owns — its
  # root, an ancestor of it, or anything under `<vct_root>/.genesis` outside the
  # workers directory (`WorkspaceWorktree.framework_root?/1`) — is answered `:ok`
  # after ONE error, BEFORE the background-job reap and before
  # `Worktrees.destroy/3`, so this teardown never even starts on it. The agent's
  # own `<vct_root>/.genesis/workers/<worker>` worktree is not a framework path
  # and is reclaimed as usual; `Worktrees.destroy/3` keeps the same guard as the
  # last line of defence.
  defp destroy_worktree(worktree_path, repo_root, branch_name) do
    if WorkspaceWorktree.framework_root?(worktree_path) do
      Logger.error(
        "WorktreeManager: Refusing to tear down framework repository path #{worktree_path}: " <>
          "the VCT framework repository is never destroyed by worktree reclaim"
      )

      :ok
    else
      # A detached background job whose cwd is inside this directory must never
      # outlive it — a still-running job would hold the dir open and break rm_rf.
      safe_reap(worktree_path)

      # rm_rf → worktree prune → branch delete live in `Worktrees.destroy/3` so
      # the workspace member cleanup uses the SAME teardown.
      Worktrees.destroy(repo_root, worktree_path, branch_name)
    end
  end

  # Tears down EVERY worktree an agent tracks: one for an ordinary agent, one
  # per member repository for a workspace run. The primary is destroyed first,
  # preserving the single-worktree behaviour/order exactly.
  defp destroy_tracked_worktrees(agent_info) do
    Enum.each(WorktreeRegistry.all(agent_info), fn worktree ->
      destroy_worktree(worktree.worktree_path, worktree.repo_root, worktree.branch_name)
    end)
  end

  # A monitor ref may be ABSENT on an entry built from a durable rebuild or from
  # a registration whose agent process is unknown — demonitoring `nil` raises.
  defp demonitor(ref) when is_reference(ref), do: Process.demonitor(ref, [:flush])
  defp demonitor(_ref), do: :ok

  # Reaps detached background jobs rooted in a worktree before its directory is
  # removed. `reap_under/1` is documented total, but it crosses a
  # `GenServer.call`, so teardown must survive ANY failure mode of the registry.
  defp safe_reap(prefix) do
    try do
      BackgroundJobs.reap_under(prefix)
    rescue
      error ->
        Logger.warning(
          "WorktreeManager: Failed to reap background jobs under #{prefix}: #{inspect(error)}"
        )

        :ok
    catch
      :exit, reason ->
        Logger.warning(
          "WorktreeManager: Failed to reap background jobs under #{prefix}: #{inspect(reason)}"
        )

        :ok
    end
  end

  # Cleans up orphaned `evogit-agent-*` branches from previous runs.
  # Matches all branches with the `evogit-agent-` prefix and deletes each one.
  # Called during initialization to prevent stale branches from accumulating.
  defp clean_orphaned_branches(repo_root) do
    case Git.list_branches(repo_root, "evogit-agent-*") do
      {:ok, branches} ->
        Enum.each(branches, fn branch ->
          Logger.info("WorktreeManager: Cleaning up orphaned branch #{branch}")
          Worktrees.delete_branch_tolerant(repo_root, branch)
        end)

      {:error, {tag, output}} ->
        Logger.warning(
          "WorktreeManager: Failed to list evogit-agent-* branches for cleanup: " <>
            "{#{inspect(tag)}, #{inspect(output)}}"
        )
    end

    :ok
  end

  # --- Crash-restart re-monitoring (Bug 3) ---

  # Rebuilds the agents/monitors registrations from scheduler ETS after a
  # WorktreeManager-only restart. The manager's in-memory maps were lost with
  # the crash, but running agents' `:evogit_sched_meta` rows still carry their
  # live worktree path + session pid (Dispatch.try_dispatch/2 sets both
  # BEFORE the session's `Setup.bind_worktree/2` requests the worktree) and
  # their `:evogit_agent_summary` row carries `repo_root`/`task_local_id`.
  # Re-monitor them so `:DOWN`-driven cleanup keeps working for agents whose
  # worktrees predate the crash — otherwise their worktree dirs + branches leak
  # until the next full BEAM restart.
  #
  # Tolerant by construction: agents that died while the manager was down have
  # their rows reaped by the scheduler (or are skipped here); a monitor on an
  # already-dead pid delivers an immediate `:DOWN`, which flows through the
  # normal cleanup path. Queued/not-yet-created agents (worktree nil, or no
  # session_pid) are skipped — they register when they make their create
  # request. Never crashes init.
  defp rebuild_monitors(state) do
    case :ets.whereis(:evogit_sched_meta) do
      :undefined ->
        state

      _tid ->
        :ets.foldl(
          fn {agent_id, meta}, acc -> rebuild_monitor(acc, agent_id, meta) end,
          state,
          :evogit_sched_meta
        )
    end
  end

  # Re-monitors a single live agent. The rebuilt entry shape EXACTLY matches
  # what `handle_info({:DOWN, ...})` and `destroy_tracked_worktrees/1` expect on
  # the normal path: the primary `%{worktree_path, repo_root, branch_name,
  # base_sha}` mirror, `status: :live`, `monitor_ref` and the `:worktrees` list
  # (primary first, then every member worktree the durable `member_worktrees`
  # map records) plus the reverse `monitors` map entry — so cleanup after the
  # restart is identical to the normal path.
  #
  # A WORKSPACE agent's durable `repo_root` is the workspace's PHYSICAL directory
  # (a path inside `<data_dir>/vct`), never the repository its own worktree
  # belongs to, so the primary entry derives its root from the worktree PATH
  # (`<vct_root>/.genesis/workers/<worker>` names the VCT root). The entry is
  # also flagged `keep_on_exit: true`, exactly like the live registration
  # `register_worktrees/4` makes: a normal exit leaves a completed run's member
  # worktrees and their shared deliverable branch standing.
  defp rebuild_monitor(state, agent_id, meta) do
    with %{worktree: worktree, session_pid: session_pid, task_number: task_number}
         when is_binary(worktree) and is_pid(session_pid) and is_integer(task_number) <- meta,
         {:ok, agent_state} <- Store.get_agent_state(agent_id),
         %{task_local_id: task_local_id, repo_root: repo_root} <- agent_state,
         true <- is_integer(task_local_id),
         false <- Map.has_key?(state.agents, agent_id) do
      ref = Process.monitor(session_pid)

      members = WorktreeRegistry.workspace_worktrees(meta, task_local_id)

      primary =
        WorktreeRegistry.worktree(
          worktree,
          primary_repo_root(worktree, repo_root, members),
          Worktrees.branch_for(meta, task_local_id, meta.spec),
          meta_base_sha(meta)
        )

      entry =
        WorktreeRegistry.put(
          %{status: :live, monitor_ref: ref, keep_on_exit: members != []},
          [primary | members]
        )

      %{
        state
        | agents: Map.put(state.agents, agent_id, entry),
          monitors: Map.put(state.monitors, ref, agent_id)
      }
    else
      _ ->
        state
    end
  end

  # The repository root of the rebuilt PRIMARY worktree: an ordinary agent keeps
  # its durable root (the path derivation yields the same root), while a
  # WORKSPACE agent derives it from the worktree PATH, because its durable root
  # names the workspace's physical directory inside the VCT tree.
  defp primary_repo_root(worktree, durable_root, members) do
    derived = Worktrees.repo_root_from_worktree(worktree)

    if members != [] or not usable_root?(durable_root) do
      derived
    else
      durable_root
    end
  end

  defp usable_root?(root), do: is_binary(root) and root != ""
end
