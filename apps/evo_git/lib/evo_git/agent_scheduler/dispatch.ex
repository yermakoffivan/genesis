defmodule EvoGit.AgentScheduler.Dispatch do
  @moduledoc """
  Agent registration, dispatching, and queue processing for the AgentScheduler.

  Handles creating agent entries in ETS, dispatching agents to worktrees,
  auto-committing pending changes, and processing the agent queue. Model
  selection for registered agents can be driven by the user model-selection
  script (`EvoGit.CustomAgents.ModelSelector`) and custom agent defaults
  (`EvoGit.CustomAgents`).

  The resume/retry decision of a dispatch lives in
  `EvoGit.AgentScheduler.ResumePlan` (`resume_plan/5` here is its delegator):
  the persisted identity, branch and worktree base of a resumed run are resolved
  there, never in this module.
  """

  require Logger

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.ModelSelection
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.SpawnFacts
  alias EvoGit.AgentScheduler.State
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.AgentScheduler.WorkspaceDispatch
  alias EvoGit.AgentSpec
  alias EvoGit.Config.Keys
  alias EvoGit.AgentScheduler.Subagents

  # --- Agent Registry ---

  @doc """
  Registers a new agent in the ETS tables and returns the agent ID and updated state.

  Assigns agent IDs, computes task-local IDs,
  and writes both the agent state and scheduler metadata ETS tables.

  `opts[:agent_id]` requests an EXPLICIT id — the id a previous run of the SAME
  logical agent persisted (a resume). It is adopted only when it is FREE: no
  live `EvoGit.Agent.Session` is registered under it and no non-terminal
  `:evogit_agent_summary` row claims it. A taken id fails CLOSED
  (`{:error, {:agent_id_taken, id}}`) with NOTHING written to ETS or the store
  and no counter movement. Any non-positive/non-integer value is ignored and
  the id is allocated normally.

  `opts[:spawn_turn]` / `opts[:spawn_index]` are the spawn FACTS of a child run
  (where in the parent's tool batch it was started); integer values are merged
  onto the stored spec's opts, so they survive on the `%SchedMeta{}` row.

  With no `:agent_id` the allocation is byte-identical to the 7-arity form
  (which every existing call site keeps using).
  """
  @spec register_agent(
          State.t(),
          AgentSpec.t(),
          GenServer.from() | nil,
          pos_integer() | nil,
          non_neg_integer(),
          String.t() | nil,
          pos_integer() | nil,
          keyword()
        ) ::
          {pos_integer(), State.t()} | {:error, term()}
  def register_agent(state, spec, from, parent_id, depth, task_id, task_number, opts \\ [])

  def register_agent(
        %State{} = state,
        %AgentSpec{} = spec,
        from,
        parent_id,
        depth,
        task_id,
        task_number,
        opts
      )
      when is_list(opts) do
    spec = inherit_model_selection(spec, parent_id)

    with {:ok, id} <- SpawnFacts.resolve_agent_id(state, opts),
         {:ok, selection} <- resolve_selection(state, spec, parent_id, depth, task_id) do
      do_register_agent(
        state,
        spec,
        selection,
        from,
        parent_id,
        depth,
        task_id,
        task_number,
        id,
        opts
      )
    end
  end

  defp do_register_agent(
         state,
         spec,
         selection,
         from,
         parent_id,
         depth,
         task_id,
         task_number,
         id,
         opts
       ) do
    # Resolve the repo root BEFORE anything is written. A workspace POINT that
    # reached dispatch without its admitted workspace facts can never be a git
    # repo (the workspace itself is backed by the VCT root repo, so a `git init`
    # in there would corrupt the materialized tree), so it is refused here with
    # nothing written to ETS or the store and no counter movement.
    case resolve_agent_repo_root(spec, state) do
      {:error, reason} ->
        {:error, reason}

      agent_repo_root ->
        do_register_agent(
          state,
          spec,
          selection,
          from,
          parent_id,
          depth,
          task_id,
          task_number,
          id,
          opts,
          agent_repo_root
        )
    end
  end

  defp do_register_agent(
         state,
         spec,
         selection,
         from,
         parent_id,
         depth,
         task_id,
         task_number,
         id,
         opts,
         agent_repo_root
       ) do
    # The spawn facts become part of the STORED spec, so the `%SchedMeta{}` row
    # carries where in the parent's batch this child started.
    spec = %{spec | opts: Keyword.merge(spec.opts, SpawnFacts.spawn_facts(opts))}

    # Compute per-task local agent ID (display/branch naming only)
    task_local_id = Map.get(state.task_local_counters, task_id, 1)

    state = %{
      state
      | task_local_counters: Map.put(state.task_local_counters, task_id, task_local_id + 1)
    }

    # Track total agents spawned per task (for stats reporting)
    state = %{
      state
      | task_agent_counts: Map.update(state.task_agent_counts, task_id, 1, &(&1 + 1))
    }

    # Agent summary table: the agent process's read model (spatial/temporal state)
    # Resolve the whole selection before any ETS/counter mutation. Resource
    # identity stays separate from the legacy selection id and request model.
    resolved_model_id = selection.model_id
    resolved_model = selection.llm_model

    # A per-AGENT-RUN cache/routing identity: every turn of this agent (and
    # every retry/compression call it makes) shares one provider cache key,
    # while distinct agents/subagents get distinct ones. The ACCOUNT provider is
    # the primary signal — a legacy/non-canonical selection can carry a bare
    # `llm_model` with no provider part — falling back to the model spec.
    # Provider-gated inside the helper, so non-OpenAI params stay byte-identical.
    identity_provider =
      EvoGit.Config.Schema.LLM.provider_from_model(
        Keys.get(selection, :provider) || resolved_model
      )

    resolved_params =
      EvoGit.Config.Schema.LLM.with_cache_identity(
        selection.llm_generation_params,
        cache_identity_scope(task_id, id),
        identity_provider
      )

    warn_missing_cache_identity(id, task_id, identity_provider, resolved_params)

    resolved_context_window = selection.llm_context_window

    Store.put_agent_state(id, %AgentState{
      context_node: spec.context_node,
      current_commit: spec.phylo_node && spec.phylo_node.current_commit,
      llm_model: resolved_model,
      llm_generation_params: resolved_params,
      llm_context_window: resolved_context_window,
      model_id: resolved_model_id,
      provider_profile_id: selection.provider_profile_id,
      model_spec: selection.model_spec,
      model_id_locked: Keyword.get(spec.opts, :model_id_locked, false) == true,
      max_retries: state.max_retries,
      max_depth: state.max_depth,
      max_turns: resolve_max_turns(state, spec, parent_id),
      parent_id: parent_id,
      objective: spec.objective,
      repo_id: spec.repo_id,
      repo_root: agent_repo_root,
      task_local_id: task_local_id,
      archive: Keyword.get(spec.opts, :archive, false),
      repo_notes: spec.repo_notes
    })

    # Scheduler metadata table: scheduling bookkeeping
    Store.put_sched_meta(id, %SchedMeta{
      id: id,
      depth: depth,
      status: :pending,
      from: from,
      parent_id: parent_id,
      task_id: task_id,
      task_number: task_number,
      mode: session_mode(spec, depth),
      spec: spec
    })

    # Graceful-cancel registration guard: if the task is in the cancelling
    # marker (a graceful cancel is in flight), immediately put the newly
    # registered agent into cancel-grace — append the cancel notification
    # message and set cancel_requested so it enters grace at its first loop
    # top. This covers subagents spawned in the cancel window, crash-retries,
    # and queued agents starting late. The check is a cheap ETS lookup keyed
    # by task_id. task_id may be nil for agents spawned without a task.
    if is_binary(task_id) and EvoGit.AgentScheduler.cancelling_task?(task_id) do
      Store.append_pending_user_message(id, EvoGit.AgentScheduler.cancel_message())
      Store.set_cancel_requested(id)
    end

    # An ADOPTED (explicit) id may be higher or lower than the counter; the
    # counter only ever moves past every id this scheduler has handed out, so a
    # later allocation can never collide with an adopted one.
    state = %{state | next_agent_id: max(state.next_agent_id, id + 1)}
    {id, state}
  end

  # The conversation scope for a registered agent: the task id (16-hex GUID)
  # plus the scheduler-unique agent id makes it stable across every turn of the
  # run and distinct across agents/subagents. A missing task id still gets a
  # per-agent scope rather than none. The `genesis-` prefix is NOT applied here
  # — `EvoGit.Config.Schema.LLM.cache_identity/1` is its single owner.
  defp cache_identity_scope(task_id, agent_id) when is_binary(task_id) and task_id != "",
    do: "#{task_id}-#{agent_id}"

  defp cache_identity_scope(_task_id, agent_id), do: "agent-#{agent_id}"

  # Hardening: a cache-capable ACCOUNT whose registered params still carry no
  # `prompt_cache_key` would miss the provider prompt cache on EVERY turn with
  # no trace at all, so name the agent and the task once instead of staying
  # silent. An explicit user `provider_options[:prompt_cache_key]` (or, for
  # codex, `:session_id`) counts as present — explicit configuration wins and is
  # not a skip.
  defp warn_missing_cache_identity(id, task_id, provider, params)
       when provider in [:openai, :openai_codex] do
    if cache_identity_present?(params) do
      :ok
    else
      Logger.warning(
        "AgentScheduler: no prompt cache identity attached for agent #{id} " <>
          "(task #{inspect(task_id)}): account provider #{inspect(provider)} is " <>
          "cache-capable but provider_options is not a keyword list, so every turn " <>
          "will miss the provider prompt cache"
      )
    end
  end

  # Every other provider (and an unresolved one) is deliberately left alone: an
  # undeclared `provider_options` key is a hard request-time error there, so
  # byte-identical params are the correct outcome, not a skip.
  defp warn_missing_cache_identity(_id, _task_id, _provider, _params), do: :ok

  defp cache_identity_present?(params) when is_list(params) do
    if Keyword.keyword?(params) do
      case Keyword.get(params, :provider_options) do
        options when is_list(options) ->
          Keyword.keyword?(options) and
            (Keyword.has_key?(options, :prompt_cache_key) or
               Keyword.has_key?(options, :session_id))

        _options ->
          false
      end
    else
      false
    end
  end

  defp cache_identity_present?(_params), do: false

  @doc """
  Computes the next task number by scanning the `.genesis/workers/` directory.
  Returns max+1 of existing `worker_T<n>_A<m>` entries, or 1 if none/empty.
  """
  @spec next_task_number(String.t()) :: pos_integer()
  def next_task_number(repo_root) do
    workers_dir = Worktrees.workers_dir(repo_root)

    case File.ls(workers_dir) do
      {:ok, entries} ->
        entries
        |> Enum.reduce(0, fn entry, max_acc ->
          case parse_task_number(entry) do
            nil -> max_acc
            n -> max(max_acc, n)
          end
        end)
        |> Kernel.+(1)

      {:error, _} ->
        1
    end
  end

  defp parse_task_number("worker_T" <> rest) do
    with [num_str | _] <- String.split(rest, "_", parts: 2),
         {n, _} <- Integer.parse(num_str) do
      n
    else
      _ -> nil
    end
  end

  defp parse_task_number(_), do: nil

  # --- Dispatch ---

  @doc """
  Dispatches an agent by computing the worktree path and starting its session.

  The GenServer phase (this function) is fast: it computes the worktree path,
  stores it in sched_meta (so cancel_agent can find the worktree), and starts
  the agent's `EvoGit.Agent.Session` under `EvoGit.Agent.Session.Supervisor`.
  Worktree creation is requested by the SESSION's start task from
  `EvoGit.AgentScheduler.WorktreeManager.create_worktree_for_agent/6` (via
  `EvoGit.Agent.Session.Setup.bind_worktree/2`, with the session's own pid as
  the monitored owner; the call waits indefinitely — creation is never aborted
  by a timeout; WorktreeManager offloads the I/O to a spawned task and monitors
  the session process, so the SESSION stays answerable while the create runs).
  """
  @spec try_dispatch(State.t(), pos_integer()) :: State.t()
  def try_dispatch(%State{} = state, agent_id) do
    # Bail cleanly if either ETS entry is missing — genuine race with cleanup.
    # Returns state unchanged rather than crashing the GenServer.
    with {:ok, meta} <- Store.get_sched_meta(agent_id),
         {:ok, agent_state} <- Store.get_agent_state(agent_id) do
      do_try_dispatch(state, agent_id, meta, agent_state)
    else
      _ ->
        Logger.info("AgentScheduler: try_dispatch for #{agent_id} — entry missing, skipping")
        state
    end
  end

  defp do_try_dispatch(state, agent_id, meta, agent_state) do
    # A workspace POINT that reached dispatch without its admitted workspace
    # facts can never be a git repo — the workspace is backed by the VCT root
    # repository, so dispatching on it would let the runtime `git init` inside
    # the materialized tree. It is routed through the crash funnel: logged,
    # retried up to `agent_max_retries`, then replied as a PERMANENT failure to
    # the caller. Nothing is dispatched and no sched_meta worktree is recorded.
    case resolve_agent_repo_root(meta.spec, state) do
      {:error, reason} ->
        Logger.error("AgentScheduler: refusing to dispatch agent #{agent_id}: #{inspect(reason)}")

        {:noreply, state} =
          EvoGit.AgentScheduler.Lifecycle.handle_agent_crash(state, agent_id, reason)

        state

      agent_repo_root ->
        do_dispatch_with_root(state, agent_id, meta, agent_state, agent_repo_root)
    end
  end

  defp do_dispatch_with_root(state, agent_id, meta, agent_state, agent_repo_root) do
    retries = meta.retries
    spec = meta.spec
    task_local_id = agent_state.task_local_id

    # Phase 1 — GenServer phase (fast, no blocking I/O):
    # Compute the worktree path and store it in sched_meta BEFORE starting the
    # session, so cancel_agent can find the worktree even if the session hasn't
    # finished its setup yet.
    worktree_path =
      dispatch_worktree_path(agent_repo_root, meta, task_local_id, spec)

    # Resume/retry decisions for THIS dispatch (see `resume_plan/5`, whose owner
    # is `EvoGit.AgentScheduler.ResumePlan`): whether the durable conversation is
    # restored, which resume kind applies, the branch the run KEEPS and the
    # worktree base actually used. A crash RETRY may carry the sha of the crashed
    # run's SALVAGED work (recorded by `Lifecycle` from
    # `WorktreeManager.salvage_for_retry/2`); a PAUSE RESUME carries the
    # per-agent pause checkpoint and the persisted identity instead.
    plan = resume_plan(agent_id, spec, meta, agent_repo_root, retries)
    # `plan.spec` / `plan.meta` are the possibly base-rewritten inputs; the
    # dispatch ctx (and the stored meta row) MUST use them, never the originals.
    meta = plan.meta

    # A WORKSPACE run's durable facts are its MEMBER worktrees (`paths/3`
    # computes the task-scoped path inside every member repository, in member
    # order) and its private workspace directory (the agent's cwd inside its
    # VCT-root worktree). They are persisted BEFORE the session starts, so
    # cancel/cleanup and a crash-restart rebuild find them, and `worktree` names
    # the PRIMARY member's worktree (the single-repo consumers' value).
    #
    # A READ-ONLY project-scoped Assistant session owns NEITHER: it carries no
    # member worktree and no workspace directory, so its `%SchedMeta{}` row
    # keeps `member_worktrees: %{}` and `workspace_dir: nil`. Recording computed
    # worktree paths there would hand the tool layer a writable scope the
    # session must not have.
    {meta, sched_worktree} =
      if read_only_workspace_session?(spec) do
        {meta, worktree_path}
      else
        WorkspaceDispatch.put_facts(meta, spec, task_local_id, worktree_path)
      end

    Store.put_sched_meta(agent_id, %{meta | worktree: sched_worktree})

    # Phase 2 — Session phase (slow, concurrent):
    # Worktree creation does NOT run here. The session's START TASK requests a
    # fresh worktree from WorktreeManager (`Setup.bind_worktree/2`, call waits
    # indefinitely) once its `:starting` phase begins; WorktreeManager offloads
    # the I/O to a spawned task, so multiple agents create worktrees in parallel.
    #
    # `scheduler: self()` is explicit rather than relying on the registered
    # name: the session sends its ONE terminal `{:agent_session_result, ...}`
    # to this pid, so a named/test scheduler instance is served too.
    dispatch_ctx =
      build_dispatch_ctx(agent_id, meta, agent_state, plan, agent_repo_root, worktree_path)

    case start_session(dispatch_ctx) do
      {:ok, pid} ->
        track_session(state, agent_id, meta, sched_worktree, pid)

      # A stale registry entry (the previous session for this agent id is still
      # registered): that pid IS the agent's session, so it is tracked exactly
      # like a fresh start.
      {:error, {:already_started, pid}} ->
        track_session(state, agent_id, meta, sched_worktree, pid)

      {:error, reason} ->
        # The agent is never silently dropped: a session that cannot even start
        # is handled EXACTLY like a dispatch crash — logged, retried up to
        # `agent_max_retries` (each retry re-enters this function), and at
        # permanent failure the parent/root caller is replied an error. The meta
        # stays `:pending` (nothing was recorded on it) so a retry starts clean.
        Logger.error(
          "AgentScheduler: failed to start session for agent #{agent_id}: #{inspect(reason)}"
        )

        {:noreply, state} =
          EvoGit.AgentScheduler.Lifecycle.handle_agent_crash(
            state,
            agent_id,
            {:session_start_failed, reason}
          )

        state
    end
  end

  @doc false
  # The dispatch context — identity, spawn facts and every git fact a session
  # starts from — is assembled by `EvoGit.AgentScheduler.SpawnFacts`.
  defdelegate build_dispatch_ctx(agent_id, meta, agent_state, plan, repo_root, worktree_path),
    to: EvoGit.AgentScheduler.SpawnFacts

  @doc false
  @spec resume_plan(
          pos_integer(),
          AgentSpec.t(),
          SchedMeta.t(),
          String.t() | nil,
          non_neg_integer()
        ) :: map()
  # The resume/retry decision a dispatch makes from `spec.opts` + the meta row.
  # The OWNER is `EvoGit.AgentScheduler.ResumePlan.plan/5` (identity, branch and
  # worktree base for a crash retry, a task-level pause resume or a first
  # attempt); this long-standing `Dispatch.resume_plan/5` entry point is what
  # `do_try_dispatch/4` and the dispatch contract tests use.
  #
  # A WORKSPACE run is FORCED non-persistent (its per-member facts live in the
  # result's `repos` map, never in the single-valued durable row) and has no
  # single-valued git history, so its plan is short-circuited to the plain
  # first-attempt shape; a resume would otherwise verify candidate shas against
  # one of the member repositories. Every other spec goes to the owner.
  def resume_plan(agent_id, %AgentSpec{} = spec, meta, repo_root, retries) do
    if WorkspaceDispatch.spec(spec) do
      plain_resume_plan(spec, meta)
    else
      EvoGit.AgentScheduler.ResumePlan.plan(agent_id, spec, meta, repo_root, retries)
    end
  end

  @doc false
  # The registration opts a RESUME passes through the caller's own
  # `register_agent/8` call: the persisted `agent_id` the previous run of the
  # SAME logical agent wrote (`spec.opts[:resume_agent_id]`), so every durable
  # read keyed `(task_id, agent_id)` still resolves.
  #
  # The caller (the lead agent re-enqueuing a resume, at both ROOT registration
  # sites) does this itself: it passes these opts to `register_agent/8`, and on
  # `{:error, {:agent_id_taken, id}}` it re-registers WITHOUT them and logs ONE
  # warning — a taken id degrades to a fresh agent rather than hijacking
  # another live run.
  @spec resume_registration_opts(AgentSpec.t()) :: keyword()
  def resume_registration_opts(%AgentSpec{opts: opts}) do
    case Keyword.get(opts, :resume_agent_id) do
      id when is_integer(id) and id > 0 -> [agent_id: id]
      _absent_or_invalid -> []
    end
  end

  def resume_registration_opts(_spec), do: []

  # `ref_to_agent` keys on the SESSION monitor ref; the session sends its
  # terminal result before it stops, so result-before-:DOWN ordering holds.
  # `phase: :starting` is a best-effort mirror — the session owns the live phase
  # (`EvoGit.Agent.Session.inspect/2`).
  defp track_session(state, agent_id, meta, worktree_path, pid) do
    ref = Process.monitor(pid)

    Store.put_sched_meta(agent_id, %{
      meta
      | status: :running,
        worktree: worktree_path,
        session_pid: pid,
        phase: :starting
    })

    %{
      state
      | ref_to_agent: Map.put(state.ref_to_agent, ref, agent_id)
    }
  end

  # One supervised session per agent. The supervisor is absent in a runtime
  # started without the application tree (e.g. an isolated test scheduler);
  # that is a START failure routed through the crash/retry path below, never a
  # reason to exit the shared GenServer.
  defp start_session(dispatch_ctx) do
    case Process.whereis(EvoGit.Agent.Session.Supervisor) do
      nil ->
        {:error, :session_supervisor_not_started}

      _pid ->
        DynamicSupervisor.start_child(
          EvoGit.Agent.Session.Supervisor,
          {EvoGit.Agent.Session, dispatch_ctx}
        )
    end
  end

  # --- Auto-Commit Fallback (agent process) ---

  @doc """
  Best-effort commit of pending changes in the agent's worktree.

  Designed to run in the AGENT (exchange worker) process — not the scheduler.
  Uses `Process.get(:repo_path)` for the worktree path. This is a safety net
  called after agent execution completes (normal or max-turns).

  Git can legitimately fail here (nothing to commit, worktree in a bad
  state, merge conflict state). We handle all git adapter error tuples
  explicitly via `with` rather than a broad rescue, so failures are logged
  but never crash the agent.

  The scheduler process must NEVER call git directly.
  """
  @spec commit_pending_in_worktree() :: :ok
  def commit_pending_in_worktree do
    # A repo-less agent never commits ANYTHING: the plain `/assistant` has no
    # worktree at all, and the READ-ONLY project-scoped Assistant owns no member
    # worktree either — its member repositories are inspection-only and its own
    # tree is a directory of member symlinks. Hoisting the check ahead of the
    # workspace funnel means a wrongly provisioned repo-less session can never
    # commit a member repository (the writable workspace run is never repo-less
    # and keeps the per-member funnel unchanged).
    if Process.get(:repo_less) == true do
      :ok
    else
      # A WRITABLE WORKSPACE run has no git repository of its own: its cwd is
      # the WORKSPACE directory of member symlinks, so the funnel commits EVERY
      # member worktree this agent tracks, one repository at a time, then the
      # workspace's OWN `CONTEXT.md` on the agent's branch in its worktree of the
      # VCT root repository; git is NEVER run in the workspace directory. Every
      # other agent keeps its single-worktree behaviour byte-identically.
      case WorkspaceDispatch.commit_pending_members() do
        :ok ->
          WorkspaceDispatch.commit_pending_context()
          :ok

        :not_workspace ->
          commit_pending_single_worktree()
      end
    end
  end

  # The pre-existing single-worktree behaviour, byte-identical.
  defp commit_pending_single_worktree do
    if Process.get(:repo_less) do
      # Repo-less agents have no worktree — and their repo path may point at
      # the real Genesis source root, so running git add/commit here would
      # commit the whole Genesis repo. Never touch git for repo-less agents.
      :ok
    else
      if wt = Process.get(:repo_path) do
        do_commit_pending(wt)
      end

      :ok
    end
  end

  defp do_commit_pending(wt) do
    with {:ok, changes} when changes != "" <- Git.status(wt),
         {:ok, prev_sha} <- Git.rev_parse(wt),
         {:ok, _} <- Git.run(["add", "--all"], wt),
         {:ok, _} <- Git.commit(wt, "Agent: auto-commit fallback") do
      Logger.info("Agent: Auto-committing pending changes in worktree #{wt}")

      case Git.rev_parse(wt) do
        {:ok, ^prev_sha} ->
          Logger.debug("Agent: Auto-commit resulted in no new commit")

        {:ok, new_sha} ->
          case Git.diff_stat(wt, prev_sha, new_sha) do
            {:ok, stats} when stats != "" ->
              Logger.info("Agent: Auto-commit stats:\n#{stats}")

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    else
      {:ok, ""} ->
        :ok

      error ->
        Logger.warning(
          "Agent: Auto-commit fallback failed (best-effort, ignoring): #{inspect(error)}"
        )
    end
  end

  # --- Model Profile Resolution ---

  @doc "Inherits a locked parent's full model selection at the scheduler boundary."
  def inherit_model_selection(spec, nil), do: spec

  def inherit_model_selection(spec, parent_id) do
    case Store.get_agent_state(parent_id) do
      {:ok, parent} -> ModelSelection.inherit(spec, parent)
      :error -> spec
    end
  end

  @doc """
  Resolves selection without mutating scheduler state.
  Explicit model_spec wins over legacy ids, defaults and scripts and never falls back.
  Otherwise locked legacy ids bypass scripts and definition defaults; unlocked
  selections prefer the script, opts[:default_model_spec], then legacy/default ids.
  Errors are returned to the caller before registration; the hub must propagate them.
  """
  def resolve_selection(state, spec, parent_id, depth, task_id) do
    case ModelSelection.explicit_spec(spec) do
      {:ok, requested} ->
        ModelSelection.resolve_explicit(state, requested)

      :error ->
        requested = effective_model_id(state, spec, parent_id, depth, task_id)
        resolve_requested_selection(state, requested)
    end
  end

  # Definition defaults use the canonical wire validator, never legacy-id fallback.
  defp resolve_requested_selection(state, {:default_model_spec, requested}) do
    ModelSelection.resolve_explicit(state, requested)
  end

  defp resolve_requested_selection(state, requested) do
    if is_map(requested) or is_map(state.model_selection_config) do
      case ModelSelection.resolve(state, requested) do
        {:ok, _} = result ->
          result

        {:error, {:provider_profile_not_found, id}} when is_binary(requested) ->
          Logger.warning(
            "AgentScheduler: legacy selection #{inspect(id)} not found; using default"
          )

          ModelSelection.resolve(state, nil)

        {:error, _} = error ->
          error
      end
    else
      {id, model, params, provider} = resolve_legacy_selection(state, requested)

      {:ok,
       %{
         model_id: id,
         provider_profile_id: State.pool_id(state, id),
         model_spec: nil,
         llm_model: model,
         llm_generation_params: params,
         llm_context_window: resolve_context_window(state, id),
         provider: provider
       }}
    end
  end

  @doc """
  Resolves the model profile for an agent based on the spec's `model_id`.

  If `model_id` is nil or empty, uses the default profile from `state.model_profiles`.
  If the requested `model_id` is not found in the profiles, falls back to the default.

  Returns `{pool_id, model_spec, generation_params}`, where the first element is
  a resource POOL id (the provider/account id in canonical configurations, the
  legacy profile id otherwise), not a concrete model identifier.
  """
  @spec resolve_model_for_agent(State.t(), String.t() | nil) ::
          {String.t(), ReqLLM.model_input(), keyword()}
  def resolve_model_for_agent(%State{} = state, model_id) do
    {resolved_id, model, params, _provider} = resolve_legacy_selection(state, model_id)
    {resolved_id, model, params}
  end

  # The ONE lookup behind a LEGACY (non-canonical) selection: the pool id, the
  # model, the generation params and the provider signal all come from the SAME
  # resolved profile, so model and provider can never disagree. `nil` means no
  # profile resolved at all.
  @spec resolve_legacy_selection(State.t(), String.t() | nil) ::
          {String.t(), ReqLLM.model_input(), keyword(), atom() | nil}
  defp resolve_legacy_selection(%State{} = state, model_id) do
    case resolve_model_profile(state, model_id) do
      nil ->
        # No profiles configured at all — use state's backward-compat values
        {State.default_pool_id(state), state.llm_model, state.llm_generation_params, nil}

      profile ->
        resolved_id = Map.get(profile, :id, "default")
        model = Map.get(profile, :model, state.llm_model)
        params = EvoGit.Config.Schema.llm_generation_params(profile)
        {resolved_id, model, params, legacy_profile_provider(profile, model)}
    end
  end

  # The provider signal of a legacy selection, in precedence order:
  #
  # 1. the MODEL itself — a qualified `"openai:gpt-5.1"`, a model map carrying a
  #    `provider` key, or the `{provider, opts}` form;
  # 2. an explicit provider ON THE PROFILE (atom- or string-keyed) — a canonical
  #    STRING-keyed provider account can be projected through this same legacy
  #    arm (`state.ex`'s `fallback_default/1` → `canonical_fallback_default/1`),
  #    and `resolve_model_for_agent/2` reads `:model` atom-keyed so such an
  #    account's model falls back to `state.llm_model`;
  # 3. `nil` — a BARE legacy model string carries no provider signal anywhere in
  #    the data (such a profile is also dropped by `ProviderProfiles`), so it
  #    deliberately gets no identity. Never guess a provider, never sniff a
  #    model name.
  defp legacy_profile_provider(profile, model) do
    EvoGit.Config.Schema.LLM.provider_from_model(model) ||
      EvoGit.Config.Schema.LLM.provider_from_model(Keys.get(profile, :provider))
  end

  @doc """
  Resolves the LLM context window (tokens) for the model profile an agent with
  `model_id` is bound to.

  Resolves the profile through the SAME shared helper as
  `resolve_model_for_agent/2`, so the window and the model can never come from
  different profile-resolution paths. Returns
  `EvoGit.Config.Schema.LLM.context_window/1` of the resolved profile, or
  `EvoGit.Config.Schema.LLM.default_context_window/0` (200_000) when NO
  profile resolves — empty `model_profiles`, an unknown/nil/blank model id on
  a profile-less state, or the legacy fallback path. Never raises.
  """
  @spec resolve_context_window(State.t(), String.t() | nil) :: pos_integer()
  def resolve_context_window(%State{} = state, model_id) do
    case resolve_model_profile(state, model_id) do
      nil -> EvoGit.Config.Schema.LLM.default_context_window()
      profile -> EvoGit.Config.Schema.LLM.context_window(profile)
    end
  end

  # Selects the model profile map for a requested model id (shared by
  # `resolve_model_for_agent/2` and `resolve_context_window/2`).
  #
  # An explicit non-empty id is looked up by `:id`; a requested id that is not
  # found fall back to the first profile (with a warning); a nil/empty id uses
  # the first profile directly. Returns `nil` when no profiles are configured.
  @spec resolve_model_profile(State.t(), String.t() | nil) :: map() | nil
  defp resolve_model_profile(%State{} = state, model_id) do
    profiles = state.model_profiles

    cond do
      # Explicit model_id provided and found
      model_id != nil and model_id != "" ->
        case Enum.find(profiles, fn p -> Map.get(p, :id) == model_id end) do
          nil ->
            Logger.warning(
              "AgentScheduler: Model profile '#{model_id}' not found, falling back to default"
            )

            List.first(profiles)

          found ->
            found
        end

      # No model_id — use default profile
      true ->
        List.first(profiles)
    end
  end

  # --- Effective Model / Max-Turns Resolution ---

  # Computes the effective selection (legacy id or canonical map) for an agent.
  #
  # Priority order (highest wins):
  #
  # 1. **User-locked model** — `spec.opts[:model_id_locked]` is `true` (set by an
  #    explicit locked selection: task opts / dashboard selection): the user's
  #    explicit model choice wins over everything, so `spec.model_id` is
  #    returned immediately without consulting the script.
  # 2. **Model-selection script** — the user Elixir script from `agents.toml`
  #    (`EvoGit.CustomAgents.ModelSelector.select_model/1`): a returned selection
  #    map goes through schema validation, never legacy id lookup or fallback.
  #    An unknown legacy id retains the warn-and-fall-back-to-default behavior.
  # 3. **Definition selection** — `opts[:default_model_spec]` is a canonical
  #    custom-definition fallback, not an explicit choice or lock. Its presence
  #    requires canonical wire/schema validation, even if its value is invalid.
  # 4. **Legacy `spec.model_id` / custom-agent default** — when nil/empty,
  #    the custom definition's legacy `:model_id` is used instead.
  # 5. **Configured default** — nil uses schema defaults when available, or
  #    the first legacy profile otherwise.
  #
  # This runs in the scheduler GenServer and NEVER raises: a missing custom
  # agent definition is logged and treated as nil; script failures surface as
  # `{:error, reason}` from `select_model/1` and are logged with a fallback to
  # the definition selection or base id (validated later by resolve_selection/5).
  @spec effective_model_id(
          State.t(),
          AgentSpec.t(),
          pos_integer() | nil,
          non_neg_integer(),
          String.t() | nil
        ) :: String.t() | map() | nil | {:default_model_spec, term()}
  defp effective_model_id(_state, %AgentSpec{} = spec, parent_id, depth, task_id) do
    base_id =
      case spec.model_id do
        id when is_binary(id) and id != "" ->
          id

        _ ->
          case custom_agent_id(spec) do
            nil ->
              nil

            custom_id ->
              case EvoGit.CustomAgents.get(custom_id) do
                nil ->
                  Logger.warning(
                    "AgentScheduler: custom agent id #{inspect(custom_id)} not found; " <>
                      "falling back to default model"
                  )

                  nil

                definition ->
                  Map.get(definition, :model_id)
              end
          end
      end

    if Keyword.get(spec.opts, :model_id_locked, false) == true do
      base_id
    else
      fallback =
        case Keyword.fetch(spec.opts, :default_model_spec) do
          {:ok, selection} -> {:default_model_spec, selection}
          :error -> base_id
        end

      attrs = %{
        agent_type: if(custom_id?(spec), do: :custom, else: spec.agent_module),
        custom_agent_id: custom_agent_id(spec),
        depth: depth,
        parent_id: parent_id,
        task_id: task_id,
        objective: spec.objective
      }

      case EvoGit.CustomAgents.ModelSelector.select_model(attrs) do
        {:ok, nil} ->
          fallback

        {:ok, model_id} ->
          model_id

        {:error, reason} ->
          Logger.warning(
            "AgentScheduler: model selection script failed for agent " <>
              "(task #{inspect(task_id)}): #{inspect(reason)}; using definition/default model"
          )

          fallback
      end
    end
  end

  # Resolves the agent's SESSION MODE from the spec's `:session_mode` opt.
  #
  # `:interactive` (or its string form) is accepted for a ROOT agent only —
  # a subagent's completion barrier is an exact-count barrier
  # (`Subagents.maybe_resume_parent`), which a child session living across
  # exchanges could never satisfy, so a nested agent is ALWAYS `:oneshot`.
  # Anything else (absent, `:oneshot`, `"oneshot"`) is the default; an unknown
  # value is warned about and falls back to `:oneshot` rather than failing the
  # registration.
  @spec session_mode(AgentSpec.t(), non_neg_integer()) :: :oneshot | :interactive
  defp session_mode(%AgentSpec{} = spec, depth) do
    mode =
      case Keyword.get(spec.opts, :session_mode) do
        :interactive -> :interactive
        "interactive" -> :interactive
        value when value in [:oneshot, "oneshot", nil] -> :oneshot
        other -> warn_unknown_session_mode(other)
      end

    if depth == 0, do: mode, else: :oneshot
  end

  defp warn_unknown_session_mode(other) do
    Logger.warning(
      "AgentScheduler: unknown session_mode #{inspect(other)}; defaulting to :oneshot"
    )

    :oneshot
  end

  # Resolves the max-turns cap for a newly-registered agent.
  #
  # Custom agents are root-only in this version: when the agent is a root
  # (`parent_id` is nil) whose spec carries a `:custom_agent_id`, the custom
  # agent definition's positive-integer `:max_turns` override wins. A missing
  # definition is logged and falls back to `state.max_turns_root`. Subagents
  # (parent_id set) always use `state.max_turns` — they are never custom agents
  # in this version, but the default is kept defensive against a custom id
  # sneaking into a subagent spec.
  @spec resolve_max_turns(State.t(), AgentSpec.t(), pos_integer() | nil) :: pos_integer()
  defp resolve_max_turns(%State{} = state, %AgentSpec{} = spec, parent_id) do
    if is_nil(parent_id) do
      case custom_agent_id(spec) do
        nil ->
          state.max_turns_root

        custom_id ->
          case EvoGit.CustomAgents.get(custom_id) do
            %{max_turns: max_turns} when is_integer(max_turns) and max_turns > 0 ->
              max_turns

            nil ->
              Logger.warning(
                "AgentScheduler: custom agent id #{inspect(custom_id)} not found; " <>
                  "falling back to default max turns"
              )

              state.max_turns_root

            _definition ->
              state.max_turns_root
          end
      end
    else
      state.max_turns
    end
  end

  # Returns the custom agent id from spec.opts when it is a non-empty binary,
  # nil otherwise.
  defp custom_agent_id(spec) do
    case Keyword.get(spec.opts, :custom_agent_id) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp custom_id?(spec), do: custom_agent_id(spec) != nil

  # --- Worktree Path ---
  # The worktree path a dispatch records. Ordinary agents get the task-scoped
  # directory under the repo's `.genesis/workers/`; a WRITABLE WORKSPACE run's
  # cwd is the PLANNED `<vct_root>/.genesis/workers/<worker>/workspaces/<slug>`
  # directory inside its VCT-root worktree (`WorkspaceWorktree`), never anything
  # under a member repo. A READ-ONLY workspace session owns no such directory,
  # so it records the ordinary synthetic repo-less path — never materialized,
  # sched_meta bookkeeping only.
  defp dispatch_worktree_path(agent_repo_root, meta, task_local_id, spec) do
    # `&&` (not `and`): `spec/1` answers `nil` for a non-workspace spec.
    if WorkspaceDispatch.spec(spec) && not read_only_workspace_session?(spec) do
      WorkspaceDispatch.view_path(meta, task_local_id)
    else
      Path.join([
        agent_repo_root,
        ".genesis/workers",
        "worker_T#{meta.task_number}_A#{task_local_id}"
      ])
    end
  end

  # The DISPATCH-side discriminator of a READ-ONLY workspace session: the spec
  # carries workspace facts AND the `repo_less` flag, which is exactly what a
  # writable workspace run never does (it owns member worktrees instead).
  #
  # The stricter identity checks — a matching `:workspace_point`/`:vct_point`,
  # at least one member, no tracked member worktrees — belong to ADMISSION and
  # are decided once by `EvoGit.Agent.WorkspaceScope.read_only_workspace/1`
  # (through `EvoGit.AgentScheduler.InteractiveRoot.session_meta?/3`). Dispatch
  # branches on the repo-less flag because the FAILURE MODES are asymmetric:
  # misreading a read-only session as writable would create member worktrees and
  # hand it a writable scope, while misreading a malformed workspace spec as
  # read-only merely records no worktree and leaves every member write refused.
  defp read_only_workspace_session?(%AgentSpec{opts: opts} = spec) when is_list(opts) do
    Keyword.get(opts, :repo_less) == true and WorkspaceDispatch.spec(spec) != nil
  end

  defp read_only_workspace_session?(_spec), do: false

  # A WORKSPACE run has no single-valued git history to resume: its plan is the
  # plain first-attempt shape (no durable restore, no base resolution, therefore
  # ZERO git calls).
  defp plain_resume_plan(spec, meta) do
    %{
      spec: spec,
      meta: meta,
      worktree_resume_from: nil,
      persistent_state: false,
      restore_agent_state: false,
      resume_kind: nil,
      branch: nil
    }
  end

  # --- Repo Root Resolution ---

  @doc """
  Resolves the repo root for an agent from its spec data.

  For primary repo agents, derives from phylo_node.repo (which is either
  the repo root for top-level agents or a worktree path for subagents).

  A WORKSPACE run resolves to the workspace's PHYSICAL directory from its
  ADMITTED facts (`spec.opts[:workspace]`, normalized by
  `EvoGit.AgentScheduler.WorkspaceDispatch.spec/1`). A workspace POINT that
  reaches here WITHOUT those facts is refused loudly as
  `{:error, {:workspace_facts_missing, point}}`: a workspace is a grouping of
  member repositories backed by the VCT root repository, never an ordinary
  checkout, so handing it to the runtime as a repo root could `git init` inside
  the materialized VCT tree.
  """
  @spec resolve_agent_repo_root(AgentSpec.t(), State.t()) ::
          String.t() | nil | {:error, {:workspace_facts_missing, String.t()}}
  def resolve_agent_repo_root(%AgentSpec{} = spec, state) do
    cond do
      # A WORKSPACE run — WRITABLE or the READ-ONLY project-scoped Assistant —
      # resolves to the workspace's PHYSICAL directory. For the read-only
      # session that directory is the workspace of member symlinks, so a
      # relative read like `./<member-id>/src/x.ex` reaches the real member
      # repository. This arm sits FIRST (before the `repo_id` branching and
      # before the `repo_less` arm) because a member-scoped child keeps its
      # parent's `repo_id` (`"primary"`) and a read-only workspace session must
      # never fall into the `repo_less` arm's `"[system]"` (SelfReflective)
      # placeholder.
      workspace = WorkspaceDispatch.spec(spec) ->
        WorkspaceDispatch.repo_root(workspace, spec)

      # A workspace POINT without admitted workspace facts: refused BEFORE any
      # other arm (the `repo_less` one in particular) can answer a filesystem
      # path for it. Refusing is the only safe answer — there is no single git
      # repo to run in, and the workspace's enclosing VCT root repository must
      # never be `git init`-ed or committed into on the task's behalf.
      point = workspace_point_without_facts(spec) ->
        {:error, {:workspace_facts_missing, point}}

      Keyword.get(spec.opts, :repo_less) ->
        # The admitted-workspace arm above already decided every workspace
        # session (writable and read-only), so only a plain repo-less agent is
        # left here. Repo-less agents (e.g. self-reflective/chatbot agents) run
        # WITHOUT a git repo or worktree. Their phylo_node is nil, so the
        # regular primary-repo branch below would crash on
        # `spec.phylo_node.repo`. Resolve a plain binary instead — the real
        # Genesis source root (self-reflective agents analyze the codebase that
        # runs them) or the "[system]" placeholder. Both this and
        # `EvoGit.Runtime.SelfReflective.source_root/0` delegate to the shared
        # `EvoGit.SelfReflectiveSource.reference_path/0` (single source of
        # truth) so they always agree.
        if spec.agent_module == EvoGit.Agents.SelfReflective,
          do: "[system]",
          else: resolve_repo_less_root()

      true ->
        resolve_agent_repo_root_regular(spec, state)
    end
  end

  # The WORKSPACE POINT a spec names WITHOUT carrying admitted workspace facts,
  # as a STRING, or `nil` when it names none (or carries the facts).
  # `EvoGit.AgentScheduler.WorkspaceDispatch.spec/1` answering a
  # `%EvoGit.Core.Workspace{}` means admission already attached the facts, so
  # the ordinary workspace arm owns that spec and this helper stays inert.
  #
  # The point is looked for on every channel a spec can carry it, taking the
  # FIRST present one: the explicit `:workspace_point` / `:vct_point` opts, the
  # `:path` opt, the context node's repo, and finally the phylo node's repo (only
  # when it is a struct/map carrying `repo`). A binary or a
  # `%EvoGit.VCT.Path{}` both count; anything else is `nil`. The verdict is pure
  # — `EvoGit.VCT.Table.workspace_point?/1` answers a plain boolean with no
  # filesystem or process access.
  defp workspace_point_without_facts(%AgentSpec{} = spec) do
    if WorkspaceDispatch.spec(spec) != nil do
      nil
    else
      spec
      |> workspace_point_candidate()
      |> workspace_point_string()
    end
  end

  defp workspace_point_candidate(%AgentSpec{} = spec) do
    opts = if is_list(spec.opts), do: spec.opts, else: []

    [
      Keyword.get(opts, :workspace_point),
      Keyword.get(opts, :vct_point),
      Keyword.get(opts, :path),
      repo_field(spec.context_node),
      repo_field(spec.phylo_node)
    ]
    |> Enum.find(&present_point?/1)
  end

  # `%{repo: repo}` matches any struct or map carrying the key and never matches
  # `nil` (a repo-less spec's phylo node), so the extraction is total.
  defp repo_field(%{repo: repo}), do: repo
  defp repo_field(_node), do: nil

  defp present_point?(point) when is_binary(point), do: point != ""
  defp present_point?(%EvoGit.VCT.Path{}), do: true
  defp present_point?(_point), do: false

  defp workspace_point_string(nil), do: nil

  defp workspace_point_string(point) when is_binary(point) do
    if EvoGit.VCT.Table.workspace_point?(point), do: point, else: nil
  end

  defp workspace_point_string(%EvoGit.VCT.Path{} = point) do
    string = to_string(point)
    if EvoGit.VCT.Table.workspace_point?(string), do: string, else: nil
  end

  defp workspace_point_string(_point), do: nil

  # Regular repo-root resolution: the repo the spec's OWN phylo node points at,
  # with the `.genesis/workers/` suffix stripped. The PRIMARY id always reaches
  # it; a workspace member is resolved by the workspace arm above, and any other
  # non-primary id falls back to the same phylo fact rather than a nil root the
  # dispatch could not name a worktree in (total, never raising).
  defp resolve_agent_repo_root_regular(%AgentSpec{repo_id: "primary"} = spec, _state) do
    Worktrees.repo_root_from_worktree(spec.phylo_node.repo)
  end

  defp resolve_agent_repo_root_regular(%AgentSpec{phylo_node: %{repo: repo}}, _state)
       when is_binary(repo) do
    Worktrees.repo_root_from_worktree(repo)
  end

  defp resolve_agent_repo_root_regular(_spec, _state), do: nil

  # Repo-less root resolution — single source of truth:
  # `EvoGit.SelfReflectiveSource.reference_path/0` (`:self_reflective_source_root`
  # app env → `GENESIS_SOURCE_ROOT` env var → the reserved VCT link at
  # `vct:///genesis-source` when it points at a valid Genesis checkout (the
  # supported "override" is re-pointing that link; the step is skipped while
  # the `:self_reflective_source_dir` app env seam is set) → the managed clone
  # at `SelfReflectiveSource.source_dir/0` when valid) with the terminal
  # `File.cwd!()` (dev = the genesis repo itself) → "[system]" fallback.
  # `EvoGit.Runtime.SelfReflective.source_root/0` delegates to the same
  # reference_path/0 so both agree.
  defp resolve_repo_less_root do
    EvoGit.SelfReflectiveSource.reference_path() || File.cwd!() || "[system]"
  end

  # --- Queue Processing ---

  @doc """
  Drains the agent queue after a resume, dispatching each queued agent.
  """
  @spec dispatch_queued_agents(State.t()) :: State.t()
  def dispatch_queued_agents(%State{queue: queue} = state) do
    case :queue.out(queue) do
      {{:value, agent_id}, rest_queue} ->
        state = %{state | queue: rest_queue}
        state = try_dispatch(state, agent_id)
        dispatch_queued_agents(state)

      {:empty, _} ->
        state
    end
  end

  @doc """
  Processes the agent queue, dispatching ready agents and resuming parent agents.
  """
  @spec process_queue(State.t()) :: State.t()
  def process_queue(%State{paused: true} = state), do: state

  def process_queue(%State{queue: queue} = state) do
    case :queue.out(queue) do
      {{:value, agent_id}, new_queue} ->
        state = %{state | queue: new_queue}

        case Store.get_sched_meta(agent_id) do
          {:ok, %{status: :ready} = meta} ->
            # Ready parent agent - resume with its persistent worktree
            state = Subagents.dispatch_ready_parent(state, agent_id, meta)
            process_queue(state)

          {:ok, _meta} ->
            # Regular agent - dispatch with a fresh worktree (WorktreeManager
            # creates/reclaims it)
            state = try_dispatch(state, agent_id)
            process_queue(state)

          :error ->
            # Agent was already recycled; skip stale queue entry
            Logger.debug("AgentScheduler: Skipping stale queue entry for agent #{agent_id}")
            process_queue(state)
        end

      {:empty, _} ->
        state
    end
  end
end
