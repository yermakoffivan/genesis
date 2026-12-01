defmodule EvoGit.AgentScheduler.Subagents do
  @moduledoc """
  Subagent validation, spawning, and result tracking for the AgentScheduler.

  Handles validating subagent specs (depth, ignored paths, spatial contracts),
  spawning validated subagents with pre-delegation cleanliness checks,
  tracking subagent results, and resuming parent agents when all subagents complete.

  A parent's batch is only lost if nobody is left to deliver it to. When the
  parent's waiter is nil or already dead (a crashed session being retried under
  the same agent id), `dispatch_ready_parent/3` RETAINS the results on the
  `%SchedMeta{}` row instead of dropping them, and
  `EvoGit.AgentScheduler.reattach_sub_agents/3` hands them to the resumed parent
  through `EvoGit.AgentScheduler.SubagentReattach`.
  """

  require Logger

  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.State
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.WorkspaceDispatch
  alias EvoGit.AgentScheduler.SubagentReattach
  alias EvoGit.AgentScheduler.Dispatch

  # --- Validation and Spawning ---

  @doc """
  Validates and spawns subagents. Each spec is validated independently;
  failed specs get an error result, valid specs are spawned.

  Performs pre-delegation cleanliness (auto-commit), marks the parent as :waiting,
  then validates and registers each subagent spec.
  """
  @spec spawn_validated_subagents(
          pos_integer(),
          SchedMeta.t(),
          [EvoGit.AgentSpec.t()],
          GenServer.from(),
          State.t()
        ) :: {:noreply, State.t()}
  def spawn_validated_subagents(parent_id, %SchedMeta{} = parent, specs, from, %State{} = state) do
    # Get parent agent state for validation context.
    # Parent entry may be reaped by cancel_agent while a subagent spawn is in flight.
    case Store.get_agent_state(parent_id) do
      {:ok, parent_agent_state} ->
        # Pre-Delegation Cleanliness: the parent agent commits its pending changes
        # BEFORE calling spawn_sub_agents (done in the agent process via
        # Dispatch.commit_pending_in_worktree/0, not in the scheduler).

        # Mark parent as :waiting
        Logger.info(
          "AgentScheduler: Agent #{parent_id} yielding to spawn #{length(specs)} subagents"
        )

        parent = %{parent | status: :waiting}
        Store.put_sched_meta(parent_id, parent)

        # A FRESH batch always starts clean: every batch field below is
        # OVERWRITTEN (never merged) and any re-attach waiter left over from an
        # earlier crash-resume is stale — a parent blocked in `spawn_sub_agents/2`
        # cannot also be blocked in `reattach_sub_agents/3` — so its timer must
        # not fire against this new batch. See `SubagentReattach`.
        state = SubagentReattach.discard_waiter(state, parent_id)

        # Single reduce: validate, register, and build all collections in one pass.
        {sub_ids_rev, sub_agent_indices, invalid_results, state} =
          specs
          |> Enum.with_index()
          |> Enum.reduce({[], %{}, %{}, state}, fn {spec, idx},
                                                   {sub_ids_rev, sub_agent_indices_acc,
                                                    invalid_acc, state_acc} ->
            case validate_single_subagent(parent_id, parent, spec, parent_agent_state, state) do
              :ok ->
                case Dispatch.register_agent(
                       state_acc,
                       spec,
                       _from = nil,
                       parent_id,
                       parent.depth + 1,
                       parent.task_id,
                       parent.task_number,
                       # Spawn FACTS of this child: its position in the
                       # parent's tool batch (`idx`, from `with_index/1`)
                       # and the turn that issued it (threaded by
                       # `SubagentProcessing`). `:agent_id` is a
                       # fail-closed pass-through for a whole-tree resume —
                       # an id a LIVE run still holds is refused — and is
                       # `nil` today, so behaviour is unchanged.
                       spawn_index: idx,
                       spawn_turn: Keyword.get(spec.opts, :spawn_turn),
                       agent_id: Keyword.get(spec.opts, :agent_id)
                     ) do
                  {:error, reason} ->
                    {sub_ids_rev, sub_agent_indices_acc,
                     Map.put(invalid_acc, idx, {:error, reason}), state_acc}

                  {sub_id, state_acc} ->
                    {[sub_id | sub_ids_rev], Map.put(sub_agent_indices_acc, sub_id, idx),
                     invalid_acc, state_acc}
                end

              {:error, reason} ->
                Logger.warning(
                  "AgentScheduler: Subagent #{idx} failed validation: #{inspect(reason)}"
                )

                {sub_ids_rev, sub_agent_indices_acc, Map.put(invalid_acc, idx, {:error, reason}),
                 state_acc}
            end
          end)

        sub_ids = :lists.reverse(sub_ids_rev)

        # Track pending subagents, pre-failed results, and index mapping on the parent
        Store.put_sched_meta(parent_id, %{
          parent
          | sub_agent_from: from,
            total_sub_specs: length(specs),
            pending_sub_agents: MapSet.new(sub_ids),
            sub_agent_results: invalid_results,
            sub_agent_indices: sub_agent_indices
        })

        # Dispatch all valid subagents
        state = Enum.reduce(sub_ids, state, &Dispatch.try_dispatch(&2, &1))

        # If no valid subagents, immediately reply with all errors
        if sub_ids == [] do
          results = build_ordered_results(invalid_results, length(specs))
          GenServer.reply(from, results)
          Store.put_sched_meta(parent_id, %{parent | status: :running})
          {:noreply, state}
        else
          {:noreply, state}
        end

      :error ->
        Logger.warning(
          "AgentScheduler: Parent #{parent_id} recycled while spawning subagents; replying with errors"
        )

        results = Enum.map(specs, fn _ -> {:error, :parent_recycled} end)
        GenServer.reply(from, results)
        {:noreply, state}
    end
  end

  @doc """
  Validates a single subagent spec. All checks are per-subagent.
  """
  @spec validate_single_subagent(
          pos_integer(),
          SchedMeta.t(),
          EvoGit.AgentSpec.t(),
          AgentState.t(),
          State.t()
        ) :: :ok | {:error, term()}
  def validate_single_subagent(
        parent_id,
        %SchedMeta{} = parent,
        spec,
        parent_agent_state,
        %State{} = state
      ) do
    subagent_depth = parent.depth + 1

    with :ok <- validate_subagent_depth(parent_id, subagent_depth, state),
         :ok <- validate_subagent_not_ignored(spec),
         :ok <-
           validate_spatial_contract_for_spec(parent_id, parent_agent_state, spec, parent) do
      :ok
    end
  end

  @doc """
  Checks if the subagent's depth exceeds the maximum allowed depth.
  """
  @spec validate_subagent_depth(pos_integer(), non_neg_integer(), State.t()) ::
          :ok | {:error, :max_depth_exceeded}
  def validate_subagent_depth(_parent_id, subagent_depth, state) do
    if subagent_depth > state.max_depth do
      Logger.warning(
        "AgentScheduler: Subagent depth #{subagent_depth} exceeds max #{state.max_depth}"
      )

      {:error, :max_depth_exceeded}
    else
      :ok
    end
  end

  @doc """
  Checks if the subagent's path is ignored by git.
  """
  @spec validate_subagent_not_ignored(EvoGit.AgentSpec.t()) :: :ok | {:error, :path_ignored}
  def validate_subagent_not_ignored(spec) do
    if EvoGit.Core.ContextNode.is_ignored?(spec.context_node) do
      {:error, :path_ignored}
    else
      :ok
    end
  end

  @doc """
  Builds the final results list in the same order as input specs.
  """
  @spec build_ordered_results(%{non_neg_integer() => term()}, non_neg_integer()) :: [term()]
  def build_ordered_results(sub_results, spec_count) do
    if spec_count == 0 do
      []
    else
      0..(spec_count - 1)//1
      |> Enum.map(fn idx ->
        Map.get(sub_results, idx, {:error, :unknown_error})
      end)
    end
  end

  # --- Spatial Contract Validation ---

  @doc """
  Validates that a subagent spec obeys spatial contract rules.

  A spec targets the parent's OWN repository: same-repo delegation checks that
  the child node is a descendant of (or same as) the parent node when the child
  is a read-write agent.

  A **WORKSPACE** child (`spec.opts[:workspace]`, `docs/workspace-model.md` §3)
  is scoped BY MEMBER, never by repo ownership: its member ids must be a SUBSET
  of the parent's, and no other repo rule applies at all. The parent's authority
  is its OWN live `%AgentSpec{}` (`parent_workspace/1`), never the summary row.

  `parent` is the parent's `%EvoGit.AgentScheduler.SchedMeta{}` (the row the
  scheduler holds, whose `spec` is the `%AgentSpec{}` the agent was spawned
  from); the 3-arity form passes none, i.e. "no workspace facts known", which
  refuses a workspace child.
  """
  @spec validate_spatial_contract_for_spec(
          pos_integer(),
          AgentState.t(),
          EvoGit.AgentSpec.t()
        ) :: :ok | {:error, term()}
  def validate_spatial_contract_for_spec(parent_id, parent_agent_state, spec) do
    validate_spatial_contract_for_spec(parent_id, parent_agent_state, spec, nil)
  end

  @spec validate_spatial_contract_for_spec(
          pos_integer(),
          AgentState.t(),
          EvoGit.AgentSpec.t(),
          SchedMeta.t() | EvoGit.AgentSpec.t() | nil
        ) :: :ok | {:error, term()}
  def validate_spatial_contract_for_spec(
        _parent_id,
        %{context_node: parent_context} = _parent_agent_state,
        spec,
        parent
      ) do
    if workspace_spec?(spec) do
      # A WORKSPACE child is scoped by MEMBER, not by repo ownership: it may only
      # reach members its parent already holds.
      validate_workspace_member_scope(parent_workspace(parent), spec)
    else
      # Same-repo delegation: enforce spatial hierarchy for read-write agents
      parent_path = EvoGit.Agent.Tools.Shared.normalize_relpath(parent_context.path)
      child_type = spec.agent_module.agent_type()
      child_path = EvoGit.Agent.Tools.Shared.normalize_relpath(spec.context_node.path)
      validate_spawn_spatiality(:read_write, parent_path, child_type, child_path)
    end
  end

  # --- Workspace Delegation Helpers ---

  @doc """
  Returns `true` when `spec` belongs to a VCT WORKSPACE run: its opts carry the
  parent's `:workspace` facts (`docs/workspace-model.md` §3).

  A workspace child is scoped BY MEMBER — never by repo ownership — so only
  `validate_workspace_member_scope/2` applies to it.
  Never raises: any non-`%EvoGit.AgentSpec{}` input returns `false`.
  """
  @spec workspace_spec?(term()) :: boolean()
  def workspace_spec?(%EvoGit.AgentSpec{opts: opts}) when is_list(opts),
    do: is_map(Keyword.get(opts, :workspace))

  def workspace_spec?(_spec), do: false

  @doc """
  The PARENT'S actual workspace authority: the `%EvoGit.Core.Workspace{}` facts
  of the spec the parent agent was spawned from, or `nil` when the parent is not
  a workspace run.

  A workspace run's `%EvoGit.AgentScheduler.AgentState{}` SUMMARY row carries NO
  workspace field (and `Agent.Session.Summary.apply_updates/2` drops keys it does
  not know), so `Store.get_agent_state/1` can NEVER be the source here — the
  live spec is. Both channels of a spec are honoured by
  `EvoGit.AgentScheduler.WorkspaceDispatch.spec/1`: the promoted `workspace`
  field `AgentSpec.new/5` sets from the `:workspace` opt (the channel
  `Runtime.Helpers.build_root_agent_spec/6` forwards at spawn time, and the one
  `SubagentProcessing` gives every workspace CHILD), and a hand-built spec's own
  opt.

  TOTAL: a `%SchedMeta{}`, a bare `%AgentSpec{}`, an already-built
  `%EvoGit.Core.Workspace{}`, its STRING-keyed facts map, `nil` and garbage all
  answer the facts or `nil`, never a raise.
  """
  @spec parent_workspace(SchedMeta.t() | EvoGit.AgentSpec.t() | map() | term()) ::
          EvoGit.Core.Workspace.t() | map() | nil
  def parent_workspace(%SchedMeta{spec: spec}), do: parent_workspace(spec)
  def parent_workspace(%EvoGit.AgentSpec{} = spec), do: WorkspaceDispatch.spec(spec)
  def parent_workspace(%EvoGit.Core.Workspace{} = workspace), do: workspace

  def parent_workspace(%{} = facts) do
    if Map.has_key?(facts, "members") or Map.has_key?(facts, :members), do: facts, else: nil
  end

  def parent_workspace(_parent), do: nil

  @doc """
  Validates that a WORKSPACE child only reaches members its parent already holds.

  `parent` is the parent's OWN workspace authority, normalized by
  `parent_workspace/1` — its live `%AgentSpec{}`/`%SchedMeta{}` (the real source,
  see `parent_workspace/1`), its `%EvoGit.Core.Workspace{}`, or a STRING-keyed
  facts map — already restricted to the members it may touch; a child may narrow
  that list (its requested node path scopes it to one member or to all of the
  parent's members), never widen it. A child naming a member outside the parent's
  list — or naming none at all — is refused with
  `{:error, {:workspace_member_out_of_scope, msg}}`, and so is ANY workspace
  child of a parent that is not itself a workspace run.
  """
  @spec validate_workspace_member_scope(map() | term(), EvoGit.AgentSpec.t()) ::
          :ok | {:error, term()}
  def validate_workspace_member_scope(parent, %EvoGit.AgentSpec{} = spec) do
    parent_ids = workspace_member_ids(parent_workspace(parent))
    child_ids = workspace_member_ids(WorkspaceDispatch.spec(spec))
    out_of_scope = Enum.reject(child_ids, &(&1 in parent_ids))

    cond do
      child_ids == [] ->
        {:error, {:workspace_member_out_of_scope, workspace_out_of_scope_msg([], parent_ids)}}

      out_of_scope == [] ->
        :ok

      true ->
        {:error,
         {:workspace_member_out_of_scope, workspace_out_of_scope_msg(out_of_scope, parent_ids)}}
    end
  end

  # The member ids of a workspace authority: a `%EvoGit.Core.Workspace{}` (the
  # live spec's facts) or a string-keyed facts map (`EvoGit.Core.Workspace.to_map/1`
  # and every live caller's shape); `nil`/garbage answers `[]`.
  defp workspace_member_ids(%EvoGit.Core.Workspace{} = workspace),
    do: EvoGit.Core.Workspace.member_ids(workspace)

  defp workspace_member_ids(%{} = workspace) do
    case Map.get(workspace, "members") || Map.get(workspace, :members) do
      members when is_list(members) -> members |> Enum.map(&member_id/1) |> Enum.reject(&is_nil/1)
      _ -> []
    end
  end

  defp workspace_member_ids(_workspace), do: []

  defp member_id(%EvoGit.Core.Workspace.Member{id: id}), do: id
  defp member_id(%{} = member), do: Map.get(member, "id") || Map.get(member, :id)
  defp member_id(_member), do: nil

  defp workspace_out_of_scope_msg(out_of_scope, parent_ids) do
    claimed =
      case out_of_scope do
        [] -> "its workspace names no member at all"
        ids -> "it names member(s) #{Enum.join(Enum.map(ids, &"'#{&1}'"), ", ")}"
      end

    reachable =
      case parent_ids do
        [] -> "You are not running in a workspace."
        ids -> "Your workspace holds: #{Enum.join(Enum.map(ids, &"'#{&1}'"), ", ")}."
      end

    """
    A workspace subagent may only be scoped to the members its parent already holds, but #{claimed}. #{reachable}
    Spawn the subagent with a path inside one of YOUR members ('./<member-id>' or './<member-id>/<path>'), or at './' to reach every member you own. Writing into a member outside your scope is a cross-boundary write — report the needed change back to the user or parent agent instead.
    """
  end

  @doc """
  Validates spawn spatiality rules.

  A read-write child can only be spawned on the same node or a child node
  of a read-write parent. Read-only children can be spawned anywhere.
  """
  @spec validate_spawn_spatiality(atom(), String.t(), atom(), String.t()) ::
          :ok | {:error, term()}
  def validate_spawn_spatiality(
        :read_write,
        parent_path,
        :read_write,
        child_path
      ) do
    if EvoGit.Agent.Tools.Shared.is_child_or_same_node?(parent_path, child_path) do
      :ok
    else
      {:error,
       {:spatial_contract_violation,
        """
        Subagent that requires editing permissions can only be spawned on the same node or child nodes of your assigned node.
        You attempted to spawn a read-write subagent at '#{child_path}' from your assigned node '#{parent_path}'.

        This violates the contract - you do NOT have write permission on sibling or parent nodes.
        If you need to make changes to '#{child_path}', do the following:
        1. Complete your work within your assigned node '#{parent_path}'
        2. Return and report to the user about your progress and the changes needed on '#{child_path}'
        """}}
    end
  end

  def validate_spawn_spatiality(_parent_type, _parent_path, _child_type, _child_path), do: :ok

  # --- Task-pause parking ---

  @doc """
  PARKS a parent that is blocked in `spawn_sub_agents/2` because the task is
  being PAUSED.

  Answers its batch waiter with `{:freeze, :task_pause}` (the agent side turns
  that into a pause at this very boundary) and CLEARS every batch field on the
  row — waiter, counts, results, indices and membership — so:
    * a paused CHILD can never complete this parent's batch (nobody is waiting
      for results any more);
    * the row stops looking like a live batch, and the parent's status returns to
      `:running` so its own pause report is the one terminal outcome it delivers.
  The children's work is NOT lost: each child reports its own pause to the task
  freeze and keeps its durable row, which a whole-tree resume rebuilds from.

  A parent with no batch waiter (never blocked, or a retained batch) is left
  untouched — there is nothing to park.
  """
  @spec park_for_pause(pos_integer(), SchedMeta.t()) :: :ok
  def park_for_pause(agent_id, %SchedMeta{sub_agent_from: from} = meta)
      when not is_nil(from) do
    if waiter_alive?(from), do: GenServer.reply(from, {:freeze, :task_pause})

    Store.put_sched_meta(agent_id, %{
      meta
      | sub_agent_from: nil,
        total_sub_specs: 0,
        pending_sub_agents: MapSet.new(),
        sub_agent_results: %{},
        sub_agent_indices: %{},
        status: :running
    })

    :ok
  end

  def park_for_pause(_agent_id, %SchedMeta{}), do: :ok

  # --- Result Tracking ---

  @doc """
  Stores a subagent result at the correct index in the parent's results map.

  A PAUSED child NEVER reaches this function: a task pause freezes the whole
  tree, so the parent's batch is parked and cleared by `park_for_pause/2` and
  every agent's `{:paused, info}` is reported to the task freeze
  (`EvoGit.AgentScheduler.TaskFreeze`) instead. A pause therefore fills no
  `sub_agent_results` slot, merges nothing and narrates no completion.
  """
  @spec store_sub_result(pos_integer(), pos_integer(), term(), EvoGit.AgentSpec.t() | nil) :: :ok
  def store_sub_result(parent_id, sub_id, result, _child_spec \\ nil) do
    # Parent entry may be reaped by cancel_agent while a subagent completes in flight
    case Store.get_sched_meta(parent_id) do
      {:ok, parent} ->
        idx = Map.get(parent.sub_agent_indices, sub_id)
        results = Map.put(parent.sub_agent_results, idx, result)

        Store.put_sched_meta(parent_id, %{parent | sub_agent_results: results})

      :error ->
        Logger.warning(
          "AgentScheduler: Parent #{parent_id} recycled; dropping result from subagent #{sub_id}"
        )

        :ok
    end
  end

  @doc """
  Checks if all subagents of a parent have completed and, if so, resumes the parent.

  When all results are in, marks the parent as :ready and dispatches it
  (replies to the blocked GenServer.call from the parent agent).

  A batch whose waiter is already gone — `sub_agent_from: nil`, the RETAINED
  marker set by `dispatch_ready_parent/3` after a crash — is never re-dispatched
  here: the results stay on the row for `EvoGit.AgentScheduler.reattach_sub_agents/3`,
  and this function only guarantees the agent is not left `:waiting`.
  """
  @spec maybe_resume_parent(State.t(), pos_integer()) :: State.t()
  def maybe_resume_parent(%State{} = state, parent_id) do
    # Parent entry may be reaped by cancel_agent while a subagent completes in flight
    case Store.get_sched_meta(parent_id) do
      {:ok, parent} ->
        cond do
          retained_batch?(parent) ->
            ensure_running(state, parent_id, parent)

          map_size(parent.sub_agent_results) == parent.total_sub_specs ->
            Logger.info(
              "AgentScheduler: Agent #{parent_id} ready to resume, all subagents completed"
            )

            # Parent keeps its live worktree while waiting (its process is
            # still alive, blocked on spawn_sub_agents) — resume immediately
            parent = %{parent | status: :ready}
            Store.put_sched_meta(parent_id, parent)

            if state.paused do
              %{state | queue: :queue.in(parent_id, state.queue)}
            else
              dispatch_ready_parent(state, parent_id, parent)
            end

          true ->
            state
        end

      :error ->
        Logger.warning("AgentScheduler: Parent #{parent_id} recycled; cannot resume")
        state
    end
  end

  # A batch that has been RETAINED for a future re-attach: `sub_agent_from: nil`
  # marks it, and `total_sub_specs > 0` distinguishes it from an agent that never
  # spawned subagents at all. RETAINED means COMPLETE (`dispatch_ready_parent/3`
  # only ever retains a finished batch), so an INCOMPLETE batch with a nil
  # `from` is left exactly as it is — this function is only reached again when
  # another child's result lands, which is not a state change.
  defp retained_batch?(%SchedMeta{sub_agent_from: nil, total_sub_specs: total} = parent)
       when is_integer(total) and total > 0,
       do: map_size(parent.sub_agent_results) == total

  defp retained_batch?(_parent), do: false

  # A retained batch must never leave its agent parked in `:waiting` (a gate
  # could read that as "blocked on children that will never finish"). Idempotent:
  # the common case already reads `:running` and writes nothing.
  defp ensure_running(state, _parent_id, %SchedMeta{status: :running}), do: state

  defp ensure_running(state, parent_id, %SchedMeta{} = parent) do
    Store.put_sched_meta(parent_id, %{parent | status: :running})
    state
  end

  @doc """
  Resumes a waiting parent agent. The parent keeps its LIVE worktree while
  waiting because its process is still alive (blocked on spawn_sub_agents);
  WorktreeManager reclaims the worktree only on process exit, so no worktree
  assignment is needed here.

  Two waiter shapes are handled:

  - a LIVE waiter (`{pid, tag}` whose pid is still alive, including the waiter
    installed by `EvoGit.AgentScheduler.reattach_sub_agents/3`) is answered with
    the ordered results and then the whole batch is cleared — a re-attach waiter
    is answered `{:ok, results}` because that is its call's contract;
  - a nil or DEAD waiter (the crashed/retried parent's exchange worker) is NOT
    answered — `GenServer.reply(nil, _)` would crash the scheduler — and the
    results are RETAINED for `reattach_sub_agents/3`: `sub_agent_from: nil`
    becomes the retained marker, `status: :running` keeps the agent out of
    `:waiting`, `pending_sub_agents` is cleared and `sub_agent_results` /
    `sub_agent_indices` / `total_sub_specs` stay put.
  """
  @spec dispatch_ready_parent(State.t(), pos_integer(), SchedMeta.t()) :: State.t()
  def dispatch_ready_parent(%State{} = state, agent_id, %SchedMeta{worktree: wt} = meta) do
    # A re-attach waiter is claimed FIRST: its timer must never fire against a
    # batch this function is about to hand out, and its presence tells us which
    # reply shape the caller expects.
    {state, reattach_from} = SubagentReattach.claim_waiter(state, agent_id)

    results = build_ordered_results(meta.sub_agent_results, meta.total_sub_specs)
    reply_from = meta.sub_agent_from || reattach_from
    reply_term = if is_nil(reattach_from), do: results, else: {:ok, results}

    if waiter_alive?(reply_from) do
      GenServer.reply(reply_from, reply_term)

      Store.put_sched_meta(agent_id, %{
        meta
        | status: :running,
          sub_agent_from: nil,
          pending_sub_agents: MapSet.new(),
          sub_agent_results: %{},
          sub_agent_indices: %{},
          total_sub_specs: 0
      })
    else
      Store.put_sched_meta(agent_id, %{
        meta
        | status: :running,
          sub_agent_from: nil,
          pending_sub_agents: MapSet.new()
      })

      Logger.info(
        "AgentScheduler: Agent #{agent_id} completed its subagent batch with no live waiter; " <>
          "retaining #{map_size(meta.sub_agent_results)}/#{meta.total_sub_specs} result(s) " <>
          "for subagent re-attach"
      )
    end

    # Agent entry may be reaped by cancel_agent while a subagent completes in flight
    commit_sha =
      case Store.get_agent_state(agent_id) do
        {:ok, %AgentState{current_commit: nil}} ->
          # Repo-less parent — no worktree/commits; only used for the log below.
          "unknown"

        {:ok, agent_state} ->
          agent_state.current_commit

        :error ->
          Logger.warning(
            "AgentScheduler: Agent #{agent_id} state missing on resume; commit unknown"
          )

          "unknown"
      end

    Logger.info(
      "AgentScheduler: Waiting agent #{agent_id} resumed with persistent worktree #{wt} at commit #{commit_sha}"
    )

    state
  end

  # A `GenServer.from()` (`{pid, tag}`) with a LIVE caller. `nil` (the retained
  # marker) and a dead pid both mean "nobody is waiting"; replying to a dead pid
  # is a safe no-op send, but a nil `from` would raise inside `GenServer.reply/2`.
  defp waiter_alive?({pid, _tag}) when is_pid(pid), do: Process.alive?(pid)
  defp waiter_alive?(_from), do: false
end
