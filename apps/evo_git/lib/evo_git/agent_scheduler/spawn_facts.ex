defmodule EvoGit.AgentScheduler.SpawnFacts do
  @moduledoc """
  The spawn-side identity and context contract of `EvoGit.AgentScheduler.Dispatch`:
  explicit-id admission, the spawn FACTS a registration stores, and the dispatch
  context a session is started with.

  Extracted out of `dispatch.ex` because all three are pure functions over the
  state/meta/spec the scheduler already holds — no ETS mutation, no I/O beyond
  one registry lookup — and they are the contract the durable agent-state resume
  path consumes.

  ## Identity is stable, admission fails closed

  `agent_id` keys every durable read (`EvoGit.AgentState` rows are
  `(task_id, agent_id)`), so a resume re-registers with the id a previous run
  PERSISTED. Adopting an explicit id is only allowed when it is FREE: no live
  `EvoGit.Agent.Session` is registered under it (the AUTHORITY — the unique-name
  registry that makes "one session per agent id" structural) and no
  LIVE `:evogit_agent_summary` row claims it (belt and braces for a run
  whose session pid is already gone but whose row has not settled). "Live" is
  `AgentState.live?/1` — `:running`/`:awaiting_input`/`:cancelling` — so a row
  that already settled (`nil`, `:done` or `:failed`) does not block admission.
  Anything else answers `{:error, {:agent_id_taken, id}}` and nothing is written.

  ## Spawn facts

  `:spawn_turn` is the PARENT turn that issued the batch (the same turn the
  pre-batch `pending_tool_batch.turn` marker carries) and `:spawn_index` is the
  call's position in that batch. Both are stored on the registered spec, so the
  `%SchedMeta{}` row itself says where in the tree a child came from — no reader
  has to guess from ETS ordering. Only integers are stored: a `nil` (a ROOT)
  never becomes a `nil` entry.
  """

  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.State
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.AgentSpec

  # --- Explicit-id admission ---

  @doc """
  The id a registration should use: an explicit FREE id from
  `opts[:agent_id]`, else `state.next_agent_id` (today's allocation).

  A taken id fails closed. A non-positive or non-integer `:agent_id` is IGNORED
  (it falls back to allocation) rather than crashing the scheduler.
  """
  @spec resolve_agent_id(State.t(), keyword()) :: {:ok, pos_integer()} | {:error, term()}
  def resolve_agent_id(%State{} = state, opts) do
    case Keyword.get(opts, :agent_id) do
      id when is_integer(id) and id > 0 ->
        if agent_id_free?(id), do: {:ok, id}, else: {:error, {:agent_id_taken, id}}

      _absent_or_invalid ->
        {:ok, state.next_agent_id}
    end
  end

  @doc """
  Whether an explicit id is still free — see the moduledoc for the two checks.
  """
  @spec agent_id_free?(term()) :: boolean()
  def agent_id_free?(id) do
    case EvoGit.Agent.Session.whereis(id) do
      {:ok, pid} when is_pid(pid) -> false
      _not_registered -> not live_summary_row?(id)
    end
  end

  defp live_summary_row?(id) do
    with tid when tid != :undefined <- :ets.whereis(:evogit_agent_summary),
         [{^id, row}] <- :ets.lookup(:evogit_agent_summary, id) do
      AgentState.live?(Map.get(row, :status))
    else
      _absent -> false
    end
  end

  @spawn_fact_keys [:spawn_turn, :spawn_index]

  @doc """
  The spawn facts a registration ADOPTS from `opts` — integers only, so a `nil`
  fact never turns into a `nil` entry on the stored spec.
  """
  @spec spawn_facts(keyword()) :: keyword()
  def spawn_facts(opts) do
    opts
    |> Keyword.take(@spawn_fact_keys)
    |> Enum.filter(fn {_key, value} -> is_integer(value) end)
  end

  # --- Dispatch context ---

  @doc """
  The ONE dispatch context a session is started with.

  `plan` is the map `EvoGit.AgentScheduler.Dispatch.resume_plan/5` returned, i.e.
  the spec/meta the worktree is ACTUALLY created from, and every git fact is
  derived from it:

    * `:branch` — the branch this dispatch KEEPS: the plan's resolved branch
      (`Worktrees.branch_for/3`, which reuses the PERSISTED branch a resumed run
      carries), falling back to the freshly derived
      `Worktrees.branch_name(task_number, task_local_id)` when the plan has no
      branch (a unit-level plan built outside a live scheduler). The ctx value
      and the branch `Worktrees.create_worktree/6` creates come from the SAME
      resolution function;
    * `:base_commit` — the commit the created worktree really stands on.
      AUTHORITATIVE SOURCE: `plan.worktree_resume_from || spec.phylo_node.current_commit`.
      `EvoGit.AgentScheduler.ResumePlan` REWRITES `phylo_node.current_commit` to
      the crash salvage / pause checkpoint sha (and reports it as
      `:worktree_resume_from`) and `Worktrees.create_worktree/6` reads exactly
      that field, so the two agree; the resume sha is preferred only because it
      states the intent explicitly. `nil` means "the spec carries no commit"
      (repo-less).

  `:spawn_turn` / `:spawn_index` are the child's spawn FACTS (`nil` for a ROOT),
  read from the stored spec opts — never guessed from ETS.
  """
  @spec build_dispatch_ctx(
          pos_integer(),
          SchedMeta.t(),
          EvoGit.AgentScheduler.AgentState.t() | map(),
          map(),
          String.t() | nil,
          String.t()
        ) :: keyword()
  def build_dispatch_ctx(
        agent_id,
        %SchedMeta{} = meta,
        agent_state,
        plan,
        repo_root,
        worktree_path
      ) do
    spec = plan.spec

    [
      agent_id: agent_id,
      depth: meta.depth,
      repo_root: repo_root,
      repo_id: spec.repo_id,
      worktree_path: worktree_path,
      retries: meta.retries,
      spec: spec,
      meta: meta,
      # The session's mode (`:oneshot | :interactive`), resolved at
      # registration and mirrored on SchedMeta. An interactive session yields
      # to `:awaiting_input` on a tool-free reply instead of finishing.
      session_mode: meta.mode,
      # `:persistent_state` is the TASK-WIDE durability flag (default `true`,
      # `false` opts the whole task — root plus descendants — out of durable
      # per-agent checkpoints). `:restore_agent_state` is set on a crash RETRY
      # of the SAME `agent_id` AND on a task-level PAUSE RESUME, so the rebuilt
      # session merges the persisted conversation onto its fresh dispatch
      # (fresh worktree/repo path, same identity); a first attempt always
      # starts clean.
      persistent_state: plan.persistent_state,
      restore_agent_state: plan.restore_agent_state,
      # Crash-resume-after-a-tool-call metadata (consumed by the agent-side
      # workstream; harmless when unused): the sha the retry worktree was
      # actually based on when it is NOT the task base (`nil` otherwise), and
      # the previous attempt's crash reason (`nil` on a first attempt).
      worktree_resume_from: plan.worktree_resume_from,
      retry_reason: meta.crash_reason,
      spawn_turn: Keyword.get(spec.opts, :spawn_turn),
      spawn_index: Keyword.get(spec.opts, :spawn_index),
      branch: plan_branch(plan, meta, agent_state),
      base_commit: dispatch_base_commit(plan),
      scheduler: self()
    ]
    |> put_resume_kind(plan.resume_kind)
    |> append_repo_less_ctx(spec, repo_root)
    |> append_virtual_node_ctx(spec)
    |> append_workspace_ctx(meta)
    |> append_notify_ctx(spec)
  end

  # The ONE resolved branch of this dispatch: the plan's value when it resolved
  # one (a resumed run keeps its PERSISTED branch), else the fresh formula via
  # the shared `Worktrees.branch_for/3`. Total: `agent_state` may be a struct or
  # a plain map, and the plan may be built outside a live scheduler.
  defp plan_branch(plan, meta, agent_state) do
    case Map.get(plan, :branch) do
      b when is_binary(b) and b != "" ->
        b

      _absent ->
        Worktrees.branch_for(
          meta,
          Map.get(agent_state, :task_local_id),
          Map.get(plan, :spec) || meta.spec
        )
    end
  end

  # See `build_dispatch_ctx/6`: the resume base wins when it was applied,
  # otherwise the spec's own commit IS the task base the worktree is created on.
  defp dispatch_base_commit(%{worktree_resume_from: sha}) when is_binary(sha) and sha != "",
    do: sha

  defp dispatch_base_commit(%{spec: %AgentSpec{phylo_node: %{current_commit: sha}}})
       when is_binary(sha) and sha != "",
       do: sha

  defp dispatch_base_commit(_plan), do: nil

  # Only a pause resume contributes a `:resume_kind` ctx key; every other run's
  # dispatch ctx stays exactly as it was.
  defp put_resume_kind(ctx, nil), do: ctx
  defp put_resume_kind(ctx, kind), do: Keyword.put(ctx, :resume_kind, kind)

  # For repo-less agents, carry the marker plus the resolved repo path in the
  # dispatch context: the session skips `create_worktree_for_agent` and uses
  # `repo_less_repo_path` as its `Process.get(:repo_path)`. No worktree is ever
  # created for a repo-less agent — the worktree path is synthetic (stored in
  # sched_meta for cancel lookup) and never materialized on disk.
  defp append_repo_less_ctx(ctx, spec, agent_repo_root) do
    if Keyword.get(spec.opts, :repo_less) do
      ctx ++ [repo_less: true, repo_less_repo_path: agent_repo_root]
    else
      ctx
    end
  end

  # A VCT VIRTUAL NODE carries the same marker shape as a repo-less agent: the
  # session must never create a worktree, and `repo_root` (already the node's
  # physical directory, from `Dispatch.resolve_agent_repo_root/2`) is the read
  # root. The canonical VCT point travels along for display/prompt purposes.
  # `nil` never becomes a MISSING key: `virtual_node: true` is always present
  # and `:vct_point` is present with its (possibly nil) value.
  defp append_virtual_node_ctx(ctx, spec) do
    if virtual_node_spec?(spec) do
      ctx ++ [virtual_node: true, vct_point: spec_vct_point(spec)]
    else
      ctx
    end
  end

  # The two flag channels a child spec may carry (its spec opt in atom OR
  # string form, or the struct field set by `AgentSpec.new/5`).
  defp virtual_node_spec?(%AgentSpec{} = spec) do
    spec.virtual_node == true or option_true?(spec.opts, :virtual_node)
  end

  defp virtual_node_spec?(%{opts: opts}), do: option_true?(opts, :virtual_node)
  defp virtual_node_spec?(_spec), do: false

  defp option_true?(opts, key) when is_list(opts) do
    Keyword.get(opts, key) == true or :proplists.get_value(to_string(key), opts, nil) == true
  end

  defp option_true?(_opts, _key), do: false

  defp spec_vct_point(%{opts: opts}) when is_list(opts) do
    case Keyword.fetch(opts, :vct_point) do
      {:ok, point} -> point
      :error -> :proplists.get_value("vct_point", opts, nil)
    end
  end

  defp spec_vct_point(_spec), do: nil

  # A WORKSPACE run carries its own facts into the dispatch ctx: the
  # STRING-keyed workspace map (the prompt/context and the tool layer read that
  # spelling), the agent's private view directory, its `member_id =>
  # worktree_path` map and the primary member's worktree. EVERY other spec's ctx
  # is returned unchanged, so an ordinary agent's dispatch ctx is byte-identical.
  defp append_workspace_ctx(ctx, meta) do
    case workspace_facts(Map.get(meta, :spec)) do
      nil ->
        ctx

      workspace ->
        member_worktrees = member_worktrees(meta)

        ctx ++
          [
            workspace: EvoGit.Core.Workspace.to_map(workspace),
            workspace_view: Map.get(meta, :workspace_view) || workspace_view(meta),
            member_worktrees: member_worktrees,
            workspace_primary_worktree: primary_member_worktree(workspace, member_worktrees)
          ]
    end
  end

  # The `%EvoGit.Core.Workspace{}` facts of a workspace spec (its struct field
  # or its `:workspace` opt), or `nil`. `Workspace.from_opts/1` is TOTAL.
  defp workspace_facts(%AgentSpec{} = spec) do
    EvoGit.Core.Workspace.from_opts(spec.workspace) ||
      EvoGit.Core.Workspace.from_opts(Keyword.get(spec.opts, :workspace))
  end

  defp workspace_facts(%{opts: opts}),
    do: EvoGit.Core.Workspace.from_opts(option_value(opts, :workspace))

  defp workspace_facts(_spec), do: nil

  # The spec's own view directory, when the meta row does not carry one (a
  # hand-built ctx in a unit test).
  defp workspace_view(%SchedMeta{spec: %AgentSpec{workspace_view: view}}) when is_binary(view),
    do: view

  defp workspace_view(_meta), do: nil

  defp member_worktrees(meta) do
    case Map.get(meta, :member_worktrees) do
      %{} = worktrees -> worktrees
      _absent -> %{}
    end
  end

  # The PRIMARY member's worktree (role `"primary"`, else the first member),
  # falling back to the lexicographically first tracked worktree.
  defp primary_member_worktree(workspace, member_worktrees) do
    primary_id =
      case EvoGit.Core.Workspace.primary(workspace) do
        %{id: id} -> id
        _none -> nil
      end

    Map.get(member_worktrees, primary_id) ||
      member_worktrees |> Map.values() |> Enum.sort() |> List.first()
  end

  # The value of a spec opt under either spelling (atom, else string key).
  defp option_value(opts, key) when is_list(opts) do
    case Keyword.get(opts, key) do
      nil -> :proplists.get_value(to_string(key), opts, nil)
      value -> value
    end
  end

  defp option_value(_opts, _key), do: nil

  # An optional `:notify` sink for the session's non-terminal control messages
  # (`{:agent_session_closed, tag, result}`): carried ONLY when the spec opt is
  # a `{pid, tag}` tuple with a live pid shape, because the session
  # pattern-matches the key. The key is never present with a `nil` value.
  defp append_notify_ctx(ctx, spec) do
    case Keyword.get(spec.opts, :notify) do
      {pid, _tag} when is_pid(pid) -> ctx ++ [notify: Keyword.get(spec.opts, :notify)]
      _other -> ctx
    end
  end
end
