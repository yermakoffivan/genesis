defmodule EvoGit.Agent.Session.Setup do
  @moduledoc """
  The ONE durable/per-process setup implementation used by the
  `EvoGit.Agent.Session` process and its per-exchange worker.

  Two halves with different lifetimes:

    * `bind_worktree/2` + `ensure_tmpdir/1` are the DURABLE half — allocate the
      agent's worktree (skipped entirely for a repo-less agent, and replaced by
      one worktree per member repository plus a private view directory for a
      WORKSPACE run — `docs/workspace-model.md` §3), apply the
      crash-retry wait (reported to the session as the `:retry_wait` activity phase)
      and resolve the managed per-task scratch directory. They
      run once per agent run/session, and a session runs the WHOLE call inside a
      start task (with the SESSION pid as the create `owner_pid`), so a slow
      worktree create never blocks the session process.
    * `install_process_context/3` is the PER-PROCESS half — it installs the
      identity/role/conversation-lifetime values on the process dictionary of
      whichever process is about to execute an exchange (today's agent Task, or
      a session's per-exchange worker, which starts with an EMPTY dictionary).

  The process dictionary installed here is a DERIVED projection of
  `%EvoGit.Agent.State{}`, never authoritative: the struct is the single source
  of truth and is threaded through the exchange engine, while these keys exist
  only because tools, background jobs and the completion path read them.

  `build_initial_state/3` is the state-construction half: it reads NOTHING from
  the scheduler row or the process dictionary — every value arrives in the
  supplied context — and returns the initial `%EvoGit.Agent.State{}` a run
  starts from.
  """

  require Logger

  alias EvoGit.Agent.Session.Persistence
  alias EvoGit.Agent.State
  alias EvoGit.Core.Workspace

  # The default crash-retry wait per attempt (`:agent_retry_backoff_ms` overrides it).
  @retry_backoff_default_ms 30_000

  # The process-dictionary key `EvoGit.Agents.Custom` resolves its definition
  # from (the same literal that module's own attribute carries).
  @custom_agent_id_key :custom_agent_id

  @doc """
  Installs the identity prefix and provisions the agent's worktree.

  `owner_pid` is the process `EvoGit.AgentScheduler.WorktreeManager` monitors —
  the process whose death reclaims the worktree. It defaults to `self()` (the
  Runner path, where the agent IS this process); a session passes its own pid
  (from inside its start task) so the SESSION owns the worktree for its whole
  life.

  Equivalent to `install_identity/1` followed by `request_worktree/2`, which are
  the two halves a caller may run separately. TOTAL: a repo-less agent installs
  its process context and returns `:ok` — it needs no worktree, no worktree path
  and no running `WorktreeManager`.
  """
  def bind_worktree(ctx, owner_pid \\ self()) do
    install_identity(ctx)
    request_worktree(ctx, owner_pid)
  end

  @doc """
  Installs the agent identity prefix on the process dictionary.

  No I/O: this is the cheap half of `bind_worktree/2`.
  """
  def install_identity(ctx) do
    agent_id = fetch_field!(ctx, :agent_id)
    depth = fetch_field!(ctx, :depth)
    repo_root = fetch_field!(ctx, :repo_root)
    repo_id = fetch_field!(ctx, :repo_id)

    Process.put(:evogit_agent_id, agent_id)
    Process.put(:evogit_agent_depth, depth)
    Process.put(:evogit_started_at, DateTime.utc_now() |> DateTime.to_iso8601())
    Process.put(:genesis_repo_root, repo_root)
    Process.put(:evogit_repo_id, repo_id)

    :ok
  end

  @doc """
  Provisions the agent's worktree (or, for a repo-less agent, only the process
  context), applying the crash-retry wait and logging the start.

  `owner_pid` is the process `EvoGit.AgentScheduler.WorktreeManager` monitors —
  the process whose death reclaims the worktree.

  A `ctx[:activity_reporter]` pid (the session, on the session path) receives
  `{:activity, start_task_pid, {:phase, :retry_wait}}` before the wait, so the
  wait is visible to a watcher attached while the session is still `:starting`.

  TOTAL for every ctx shape: a repo-less agent never touches WorktreeManager
  (even when it carries workspace facts), a WRITABLE workspace run touches it
  once per member worktree, and only an ordinary agent reads
  `ctx[:worktree_path]`.

  Expects `install_identity/1` to have run in this SAME process when a caller
  later resolves the scratch dir (`ensure_tmpdir/1` reads
  `:genesis_repo_root`).
  """
  def request_worktree(ctx, owner_pid) do
    agent_id = fetch_field!(ctx, :agent_id)
    repo_root = fetch_field!(ctx, :repo_root)
    retries = fetch_field!(ctx, :retries)
    spec = fetch_field!(ctx, :spec)
    meta = fetch_field!(ctx, :meta)

    repo_less = get_field(ctx, :repo_less)
    workspace = workspace_facts(ctx)

    # Provisioning order is a rule: `repo_less` ALWAYS WINS, then the workspace
    # facts, then the ordinary single-worktree create.
    #
    #   * `repo_less: true` never provisions a worktree — not even when the run
    #     also carries workspace facts (a WORKSPACE-scoped, READ-ONLY session:
    #     it reads the member repositories through the workspace's materialized
    #     directory, and spawns separate tasks for changes —
    #     `docs/workspace-model.md` §3, "Interactive sessions").
    #   * Workspace facts WITHOUT `repo_less` mean a WRITABLE WORKSPACE run: one
    #     worktree per member repository plus a private view directory.
    #   * A writable workspace run never sets `repo_less`, so the two arms never
    #     compete in practice — the order just makes the repo-less rule absolute.
    cond do
      repo_less ->
        # Repo-less ("system") mode: the agent runs WITHOUT a git worktree
        # (chatbot-style). WorktreeManager is never involved — it does not
        # monitor this agent, so there is no worktree to reclaim/prune on exit.
        # The repo path is the real Genesis source root (a WORKSPACE-scoped
        # session resolves it to the workspace's physical directory) or a
        # placeholder binary (e.g. "[system]"); git is never touched and files
        # are never written (cardinal rule). Skills loading is gated on
        # `is_binary`, so the placeholder is fine.
        repo_less_path = get_field(ctx, :repo_less_repo_path) || repo_root

        Process.put(:repo_path, repo_less_path)
        Process.put(:genesis_repo_root, repo_less_path)
        Process.put(:repo_less, true)

        Logger.info("AgentScheduler: Agent #{agent_id} starting in repo-less (system) mode")

        if retries > 0 do
          retry_wait(ctx, agent_id, retries)
        end

      workspace ->
        # A WRITABLE WORKSPACE run: one ordinary git worktree per member
        # repository (shared branch), plus this agent's private VIEW directory
        # as its cwd. Every worktree is registered with the WorktreeManager so
        # the owner's death reclaims ALL of them.
        install_workspace(ctx, workspace, agent_id, owner_pid)

        if retries > 0 do
          retry_wait(ctx, agent_id, retries)
        end

      true ->
        worktree_path = fetch_field!(ctx, :worktree_path)

        Process.put(:repo_path, worktree_path)

        # Request a FRESH worktree from WorktreeManager (indefinite wait — the
        # create call never times out, so a slow copy is waited for; a genuine
        # failure inside the create pipeline replies {:error, reason} promptly
        # instead. Creation I/O runs offloaded in WorktreeManager, which monitors
        # THIS process: if we die for any reason, the worktree is reclaimed). If
        # this fails, the task crashes (caught by the :DOWN handler / crash
        # recovery) rather than the GenServer — which is the desired behaviour:
        # setup failure triggers scheduler crash-retry, and the retry's Runner
        # requests another fresh worktree.
        case EvoGit.AgentScheduler.WorktreeManager.create_worktree_for_agent(
               agent_id,
               repo_root,
               worktree_path,
               spec,
               meta,
               owner_pid
             ) do
          {:ok, ^worktree_path} ->
            :ok

          {:error, reason} ->
            raise "Failed to create worktree for agent #{agent_id}: #{inspect(reason)}"
        end

        if retries > 0 do
          retry_wait(ctx, agent_id, retries)
        else
          Logger.info(
            "AgentScheduler: Agent #{agent_id} starting execution in worktree #{worktree_path}"
          )
        end
    end

    :ok
  end

  # The framework's own root for a workspace run: the VCT root, so nothing the
  # framework writes lands inside a member repository. `EvoGit.VCT.root_dir/0`
  # is TOTAL (it answers the configured data dir when the VCT server is
  # unreachable), and a blank answer falls back to the run's own directory
  # rather than `nil`.
  defp framework_repo_root(dir) do
    case EvoGit.VCT.root_dir() do
      root when is_binary(root) and root != "" -> root
      _unavailable -> dir
    end
  end

  # The WRITABLE WORKSPACE run's setup (docs/workspace-model.md §3): one
  # worktree per member repository on the task's shared branch, the agent's
  # private VIEW directory as its cwd, and the workspace facts installed on the
  # process dictionary.
  #
  # Reached ONLY for a run that is not repo-less: workspace facts alone do not
  # mean worktrees, so a repo-less session carrying them takes the repo-less
  # arm above and provisions nothing.
  #
  #   * every created member worktree is REGISTERED with the WorktreeManager
  #     against `owner_pid` (the session), so the session's death destroys ALL
  #     of them — exactly like the single-repo create path;
  #   * `:repo_path` is the VIEW directory (never a member repository) and
  #     `:genesis_repo_root` the VCT root, so framework scratch files never land
  #     inside a member;
  #   * `:workspace_members` is the `%{id, path, worktree}` list the sandbox
  #     turns into a positive write-root grant;
  #   * `:workspace_context_root` / `:workspace_point` are the workspace's own
  #     CONTEXT.md anchor and its canonical point.
  #
  # ANY creation failure raises, exactly like the single-worktree create path:
  # the session's crash-retry then engages instead of running half-provisioned.
  defp install_workspace(ctx, workspace, agent_id, owner_pid) do
    spec = fetch_field!(ctx, :spec)
    meta = fetch_field!(ctx, :meta)
    member_worktrees = get_field(ctx, :member_worktrees) || %{}
    view_dir = workspace_view_dir(ctx, meta, agent_id)

    created =
      case EvoGit.AgentScheduler.WorkspaceWorktrees.ensure_all(
             workspace,
             member_worktrees,
             spec,
             meta,
             agent_id
           ) do
        {:ok, created} ->
          created

        {:error, reason} ->
          raise "Failed to create workspace worktrees for agent #{agent_id}: #{inspect(reason)}"
      end

    register_workspace_worktrees(agent_id, workspace, created, spec, meta, owner_pid)

    case EvoGit.Runtime.Workspace.View.create(workspace, created, view_dir) do
      {:ok, _view_dir} ->
        :ok

      {:error, reason} ->
        raise "Failed to create workspace view for agent #{agent_id}: #{inspect(reason)}"
    end

    workspace_map = Workspace.to_map(workspace)
    members = workspace_members(workspace, created)

    Process.put(:repo_path, view_dir)
    Process.put(:genesis_repo_root, framework_repo_root(view_dir))
    Process.put(:workspace, workspace_map)
    Process.put(:workspace_view, view_dir)
    Process.put(:member_worktrees, created)
    Process.put(:workspace_primary_worktree, primary_member_worktree(workspace_map, created))
    Process.put(:workspace_context_root, workspace.path)
    Process.put(:workspace_point, workspace.point)
    Process.put(:workspace_members, members)

    Logger.info(
      "AgentScheduler: Agent #{agent_id} starting in workspace " <>
        "#{Workspace.describe(workspace)} at view #{view_dir} " <>
        "(#{map_size(created)} member worktree(s))"
    )

    :ok
  end

  # Registers EVERY created member worktree with the manager as a
  # `{worktree_path, repo_root, branch_name}` triple. The branch is the task's
  # ONE shared branch (the same one `WorkspaceWorktrees.ensure_all/5` created),
  # resolved from the agent's own durable row; a missing row leaves it `nil` and
  # the teardown reads the branch from the worktree itself.
  #
  # `keep_on_exit: true`: these worktrees and the shared branch on them ARE the
  # deliverable the run's report names (`repos` → `{commit_sha, branch_name,
  # base_sha}` per member), so a session that ends NORMALLY drops the
  # registration and leaves them standing. An abnormal exit (crash, kill,
  # shutdown) still salvages and reclaims them, so a failed run leaves no
  # residue.
  defp register_workspace_worktrees(agent_id, workspace, created, spec, meta, owner_pid) do
    branch = workspace_branch(agent_id, meta, spec)

    triples =
      Enum.map(created, fn {member_id, worktree_path} ->
        {worktree_path, workspace_member_path(workspace, member_id), branch}
      end)

    EvoGit.AgentScheduler.WorktreeManager.register_worktrees(
      agent_id,
      triples,
      owner_pid,
      keep_on_exit: true
    )
  end

  defp workspace_branch(agent_id, meta, spec) do
    case EvoGit.AgentScheduler.Store.get_agent_state(agent_id) do
      {:ok, %{task_local_id: task_local_id}} when is_integer(task_local_id) ->
        EvoGit.AgentScheduler.Worktrees.branch_for(meta, task_local_id, spec)

      _missing_row ->
        nil
    end
  end

  # The view directory the dispatch resolved (its SchedMeta row / dispatch ctx),
  # falling back to the canonical formula for a hand-built ctx.
  defp workspace_view_dir(ctx, meta, agent_id) do
    case get_field(ctx, :workspace_view) do
      view when is_binary(view) and view != "" ->
        view

      _absent ->
        EvoGit.Runtime.Workspace.View.path(Map.get(meta, :task_id), agent_id)
    end
  end

  # The `%{id, path, worktree}` list the sandbox consumes: one entry per member
  # this run created a worktree for.
  defp workspace_members(workspace, created) do
    Enum.flat_map(created, fn {member_id, worktree_path} ->
      case workspace_member_path(workspace, member_id) do
        path when is_binary(path) and path != "" ->
          [%{id: member_id, path: path, worktree: worktree_path}]

        _unresolved ->
          []
      end
    end)
  end

  defp workspace_member_path(%Workspace{members: members}, member_id),
    do: Enum.find_value(members, fn member -> if member.id == member_id, do: member.path end)

  defp workspace_member_path(_workspace, _member_id), do: nil

  # The PRIMARY member's worktree (role `"primary"`, else the first member),
  # falling back to the first tracked worktree. TOTAL: an ordinary agent carries
  # no workspace facts, so a nil/absent workspace simply has no primary member.
  defp primary_member_worktree(workspace_map, member_worktrees) do
    Map.get(member_worktrees, primary_member_id(workspace_map)) ||
      member_worktrees |> Map.values() |> Enum.sort() |> List.first()
  end

  defp primary_member_id(workspace_map) when is_map(workspace_map) do
    case Map.get(workspace_map, "members") do
      members when is_list(members) ->
        members = Enum.filter(members, &is_map/1)
        primary = Enum.find(members, &(Map.get(&1, "role") == "primary")) || List.first(members)

        case primary do
          %{"id" => id} when is_binary(id) -> id
          _none -> nil
        end

      _absent ->
        nil
    end
  end

  defp primary_member_id(_workspace_map), do: nil

  # The `%EvoGit.Core.Workspace{}` facts of a workspace run (from the dispatch
  # ctx's `:workspace` or the spec's own opt), or `nil`. TOTAL.
  defp workspace_facts(ctx) do
    case get_field(ctx, :workspace) do
      nil -> Workspace.from_opts(spec_opt(ctx, :workspace))
      value -> Workspace.from_opts(value)
    end
  end

  defp workspace_run?(workspace), do: is_map(workspace) and map_size(workspace) > 0

  # The three PROVISIONING values of a run — the view directory, the member
  # worktrees and the primary member worktree. `repo_less` ALWAYS WINS: a
  # repo-less session provisions NONE of them (a READ-ONLY, workspace-scoped
  # session, `docs/workspace-model.md` §3 "Interactive sessions"), so the values
  # are zeroed while the workspace FACTS themselves are carried unchanged.
  defp workspace_provisioning(true, _values), do: {nil, %{}, nil}

  defp workspace_provisioning(_repo_less, {view, member_worktrees, primary_worktree}),
    do: {view, member_worktrees, primary_worktree}

  # The `%{id, path, worktree}` list the sandbox turns into its positive
  # write-root grant: one entry per member THIS agent holds a worktree for.
  defp workspace_members_list(workspace_map, member_worktrees) do
    members =
      case Map.get(workspace_map, "members") do
        list when is_list(list) -> Enum.filter(list, &is_map/1)
        _absent -> []
      end

    Enum.flat_map(members, fn member ->
      id = Map.get(member, "id")
      path = Map.get(member, "path")
      worktree = is_binary(id) && Map.get(member_worktrees, id)

      if is_binary(id) and is_binary(path) and is_binary(worktree) do
        [%{id: id, path: path, worktree: worktree}]
      else
        []
      end
    end)
  end

  defp workspace_map_field(workspace_map, key) do
    case Map.get(workspace_map, key) do
      value when is_binary(value) and value != "" -> value
      _absent -> nil
    end
  end

  # The STRING-keyed workspace facts a process-dictionary entry carries (the
  # spelling the tool layer and the prompt read), or `nil`.
  defp workspace_run_facts(ctx) do
    case workspace_facts(ctx) do
      %Workspace{} = workspace -> Workspace.to_map(workspace)
      _not_a_workspace -> nil
    end
  end

  # The crash-retry wait: a bounded sleep BEFORE the run resumes, so a retry never
  # immediately re-hammers the resource that failed.
  #
  # The sleep runs in the session's start task while the session is still in
  # `:starting`, which used to be invisible to a watcher (nothing published, and the
  # session refused `{:watch, _}`). The wait is therefore REPORTED to the session
  # first: the session accepts activity from its CURRENT start task, so an attached
  # consumer sees the `:retry_wait` phase instead of a stale `:idle` projection.
  # `ctx[:activity_reporter]` is absent on the Runner path, where this whole function
  # runs in the agent's own process and there is nobody to notify.
  #
  # `:agent_retry_backoff_ms` is a call-time seam (default `@retry_backoff_default_ms`)
  # and the growth stays linear in the attempt number (30 s / 60 s / 90 s), because a
  # crash retry is usually a transient lease/slot race rather than a failing service.
  defp retry_wait(ctx, agent_id, retries) do
    delay_ms = retry_backoff_ms() * retries

    Logger.info(fn ->
      "AgentScheduler: Retrying agent #{agent_id}, attempt #{retries}; " <>
        "waiting #{delay_ms}ms before the next attempt"
    end)

    report_retry_wait(get_field(ctx, :activity_reporter))
    Process.sleep(delay_ms)
  end

  defp report_retry_wait(pid) when is_pid(pid) do
    # `self()` here is the START TASK pid, which is what the session validates the
    # message against — a send to ourselves would only litter our own mailbox.
    if pid != self(), do: send(pid, {:activity, self(), {:phase, :retry_wait}})
    :ok
  end

  defp report_retry_wait(_other), do: :ok

  # Read at CALL time and validated: a non-positive/non-integer override falls back
  # to the default instead of arming an unusable sleep.
  defp retry_backoff_ms do
    case Application.get_env(:evo_git, :agent_retry_backoff_ms, @retry_backoff_default_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _other -> @retry_backoff_default_ms
    end
  end

  @doc """
  Resolves the managed per-task scratch directory (`EvoGit.TaskTmpdir`) and
  returns its path. Does NOT install it on the process dictionary — that is
  `install_process_context/3`'s job.

  MUST run in the SAME process as `install_identity/1` (a session's start task
  runs both), because the `:per_repo` mode roots the dir at that process's
  `:genesis_repo_root`.
  """
  def ensure_tmpdir(ctx) do
    spec = fetch_field!(ctx, :spec)
    # STRICT boolean: `get_field/2` answers `nil` for an absent key, and a bare
    # `nil or x` is a `BadBooleanError` — every ordinary agent start used to
    # crash here.
    repo_less = get_field(ctx, :repo_less) == true

    # Resolve the managed per-task scratch directory (EvoGit.TaskTmpdir) once,
    # so `EvoGit.Sandbox.resolve_tmpdir/0` — and therefore every backend's
    # `TMPDIR` injection plus the framework's own temp files (commit-message
    # files, skill scripts, partial outputs) — targets the per-task dir instead
    # of a host-wide `/tmp`.
    #
    # Sharing across the task's agents:
    #   * `:system`/`:custom` modes depend ONLY on `task_id`, so every agent of
    #     the task computes the identical dir regardless of which repo it runs in.
    #   * `:per_repo` depends on the TASK's PRIMARY repo. The root agent computes
    #     it rooted at the primary repo and threads it down via
    #     `spec.opts[:task_tmpdir]` (see `SubagentProcessing.build_subagent_specs/3`),
    #     so foreign-repo subagents inherit the SAME dir instead of rooting it at
    #     their own repo.
    #
    # `:genesis_repo_root` is the agent's ORIGINAL repo root (for the root agent
    # it is the task's primary repo) — NOT `:repo_path`, which is the transient
    # worktree. It is passed as `nil` for repo-less agents so `:per_repo` falls
    # back to `:system`: the Genesis source root must NEVER receive a
    # `.genesis/tmp` dir.
    case Keyword.get(spec.opts, :task_tmpdir) do
      path when is_binary(path) ->
        path

      _ ->
        # A WORKSPACE run passes `nil` too: `:per_repo` would root the scratch
        # dir inside the workspace's VCT directory, so nothing must be created
        # there — the system tmpdir (or the task's own `:tmp` mode) applies.
        primary_repo_path =
          if repo_less or workspace_facts(ctx) != nil,
            do: nil,
            else: Process.get(:genesis_repo_root)

        EvoGit.TaskTmpdir.ensure(meta_task_id(ctx), primary_repo_path)
    end
  end

  @doc """
  Installs the per-exchange process-dictionary values.

  Accepts EITHER the scheduler's `dispatch_ctx` keyword list (the Runner path,
  where `bind_worktree/2` already ran in this process) OR a
  `%EvoGit.Agent.State{}` (a session's per-exchange worker, which inherits an
  EMPTY dictionary and therefore derives every value from the struct).

  `owner_pid` is the AGENT/session pid a background job's lifetime is bound to —
  never a tool-task pid.
  """
  def install_process_context(source, task_tmpdir \\ nil, owner_pid \\ self()) do
    ctx = process_context(source)

    Process.put(:evogit_agent_id, ctx.agent_id)
    Process.put(:evogit_agent_depth, ctx.depth)
    Process.put(:evogit_started_at, started_at())
    Process.put(:genesis_repo_root, ctx.genesis_repo_root)
    Process.put(:evogit_repo_id, ctx.repo_id)

    # Expose the agent's foreign repos to the tool layer: the dispatch-level
    # write gate (`EvoGit.Agent.Tools.maybe_block_read_only_foreign_repo/5`)
    # and the path-level scope check
    # (`EvoGit.Agent.Tools.Shared.validate_file_scope/3`) read this key to
    # determine whether the agent operates inside a read-only foreign repo.
    Process.put(:foreign_repos, ctx.foreign_repos)

    # Custom agents (EvoGit.Agents.Custom) resolve their definition at runtime
    # from this process-dict key, set before the agent loop starts (their
    # callbacks are zero-arity, so the spec cannot be passed directly).
    Process.put(:custom_agent_id, ctx.custom_agent_id)

    # Media attachments (images/audio) for the initial objective — materialized
    # into the ROOT agent's first user message (root-only gate); subagent specs
    # never carry the value, so this is nil for them.
    Process.put(:attachments, ctx.attachments)

    # Quality-level (`:quality_level`) — a SPEED ↔ QUALITY trade-off read from
    # the spec opts exactly like :attachments. Only the ROOT agent's prompt
    # gains the guidance block (the root gate); subagent specs never carry the
    # key, so their prompts stay unchanged.
    Process.put(:quality_level, ctx.quality_level)

    Process.put(:repo_path, ctx.repo_path)
    if ctx.repo_less, do: Process.put(:repo_less, true)

    # The VCT point is part of the DERIVED role a tool task inherits, so every
    # re-install (a fresh exchange worker, a subagent's first exchange) keeps it.
    if is_binary(ctx.vct_point), do: Process.put(:vct_point, ctx.vct_point)

    # A WORKSPACE run's facts are part of the DERIVED role a tool task inherits,
    # so every re-install (a fresh exchange worker, a subagent's first exchange)
    # keeps them: without them the tool layer's member-scope write gate, the
    # workspace CONTEXT anchor and the sandbox's member write grant would
    # silently disappear mid-run. An ordinary process installs NONE of these
    # keys, so its process dictionary is byte-identical.
    if workspace_run?(ctx.workspace) do
      Process.put(:workspace, ctx.workspace)
      Process.put(:workspace_view, ctx.workspace_view)
      Process.put(:member_worktrees, ctx.member_worktrees)
      Process.put(:workspace_primary_worktree, ctx.workspace_primary_worktree)
      Process.put(:workspace_context_root, workspace_map_field(ctx.workspace, "path"))
      Process.put(:workspace_point, workspace_map_field(ctx.workspace, "point"))
      Process.put(:workspace_members, workspace_members_list(ctx.workspace, ctx.member_worktrees))
    end

    Process.put(:evogit_agent_pid, owner_pid)
    Process.put(:evogit_task_id, ctx.task_id)

    # Per-dir delegation counters — per-exchange bookkeeping, so a fresh
    # exchange always starts from empty maps.
    Process.put(:delegation_hints, %{})
    Process.put(:read_delegation_hints, %{})

    if is_binary(task_tmpdir), do: EvoGit.TaskTmpdir.put_current(task_tmpdir)

    :ok
  end

  @doc """
  Builds the initial `%EvoGit.Agent.State{}` for `agent_module` running
  `objective`, reading every value from `ctx` (a keyword list or a map).

  For the DURATION of construction it temporarily installs the ctx's
  `:custom_agent_id` on the process dictionary — or removes the key when that
  ctx value is absent/blank — and restores the previous process-dictionary
  value afterwards (on every exit path, including a raise), so zero-arity
  `agent_module` callbacks that resolve a custom definition
  (`EvoGit.Agents.Custom.system_prompt/0`, `.delegation_level/0`) work BEFORE
  the per-exchange worker installs the runtime context
  (`install_process_context/3`). An unknown id still raises from
  `EvoGit.Agents.Custom`.

  Returns `{:error, :path_not_exist}` (after logging) when the agent's assigned
  node path does not exist and the agent is not repo-less. Performs NO ETS
  writes.
  """
  def build_initial_state(agent_module, objective, ctx) do
    with_custom_agent_id(ctx, fn -> do_build_initial_state(agent_module, objective, ctx) end)
  end

  defp do_build_initial_state(agent_module, objective, ctx) do
    agent_id = fetch_field!(ctx, :agent_id)
    repo_less = get_field(ctx, :repo_less) == true

    # `repo_less` ALWAYS WINS over the workspace PROVISIONING facts: a READ-ONLY,
    # workspace-scoped session creates no view directory and no member worktrees,
    # so it carries none of them while still carrying the workspace FACTS (the
    # `# Workspace` prompt section and the context anchor keep working).
    workspace = workspace_run_facts(ctx)

    {workspace_view, member_worktrees, _primary_worktree} =
      workspace_provisioning(
        repo_less,
        {get_field(ctx, :workspace_view), get_field(ctx, :member_worktrees) || %{}, nil}
      )

    # A WORKSPACE run that is NOT repo-less sits in its private VIEW directory
    # (one member symlink per member repository, never a git repository of its
    # own); a repo-less session runs at its repo-less path — for a
    # workspace-scoped one, the workspace's PHYSICAL directory.
    repo_path =
      if not repo_less and workspace_run?(workspace) do
        workspace_view || fetch_field!(ctx, :repo_path)
      else
        fetch_field!(ctx, :repo_path)
      end

    vct_point = location_fact(ctx, :vct_point)
    linked_roots = location_fact(ctx, :linked_roots) || []
    linked_missing = location_fact(ctx, :linked_missing) || []

    # Validate that the assigned node path exists
    node_path = fetch_field!(ctx, :context_node).path
    full_path = node_full_path(repo_path, node_path, workspace)

    # Repo-less agents run without a git worktree (chatbot-style) — their
    # repo_path points at the real Genesis source root or a placeholder binary
    # (e.g. "[system]"), which is not a node directory, so the existence check
    # is skipped entirely (the placeholder dir would kill the agent before it
    # starts).
    unless repo_less or File.exists?(full_path) do
      Logger.error(
        "Agent #{agent_id}: Assigned node path does not exist: #{full_path} (node_path=#{node_path})"
      )

      {:error, :path_not_exist}
    else
      parent_id = fetch_field!(ctx, :parent_id)
      foreign_repos = fetch_field!(ctx, :foreign_repos)
      repo_notes = fetch_field!(ctx, :repo_notes)
      quality_level = get_field(ctx, :quality_level)
      repo_root = fetch_field!(ctx, :repo_root)

      # Build context tree and merge into first user prompt.
      # Use :repo_path (set by scheduler to worktree path).
      #
      # The first user prompt is framed as two distinct blocks so the LLM
      # can unambiguously tell where the descriptive context/environment
      # ends and the actionable objective begins:
      #
      #   <context>...</context>
      #   ---
      #   <objective>...</objective>
      #
      # Empty/blank sections are dropped so we never emit dangling rules,
      # empty blocks, or doubled delimiters.
      #
      # The `<context>` block is assembled by the ONE shared helper
      # `ContextBuilder.build_context_block/1` — the same helper the mid-run
      # compression refresh uses (`ContextBuilder.refresh_first_user_message/2`
      # via `ContextCompression.compress_if_needed/2`), so the two can never
      # drift. The helper reads the current CONTEXT.md chain from disk plus:
      #
      #   * the delegation-authority statement — authoritatively tells THIS
      #     agent whether it is the ROOT agent (parent_id nil == depth 0) or a
      #     NESTED agent and which foreign-repo spawn authority that role
      #     carries (never the process-dict depth, which may not be populated
      #     at assembly time; skipped for repo-less agents and single-repo
      #     tasks);
      #   * the foreign-repos markdown section ("" when no non-primary repos);
      #   * the rendered repo-notes block (git-submodules awareness — "" when
      #     the repo has no gitlinks / detection failed);
      #   * the quality-level guidance (a SPEED ↔ QUALITY block for the ROOT
      #     agent ONLY — "" for subagents and repo-less agents).
      #
      # All of the above are the fields the state carries so the refresh can
      # reproduce them verbatim.
      context_block =
        EvoGit.Agent.ContextBuilder.build_context_block(%{
          node_path: node_path,
          repo_path: repo_path,
          parent_id: parent_id,
          repo_less: repo_less,
          foreign_repos: foreign_repos,
          repo_notes: repo_notes,
          quality_level: quality_level,
          agent_module: agent_module,
          # The VCT location facts: the point this run was started from and the
          # read-only linked-project roster. An agent carrying neither keeps a
          # byte-identical block.
          vct_point: vct_point,
          linked_roots: linked_roots,
          linked_missing: linked_missing,
          # The WORKSPACE-run facts: the chain renders the workspace's own
          # CONTEXT.md followed by each reached member's chain, and the prompt
          # gains the ONE `# Workspace` section. Absent for every other run, so
          # its block stays byte-identical.
          workspace: workspace,
          workspace_view: workspace_view,
          member_worktrees: member_worktrees
        })

      context_block =
        if agent_module == EvoGit.Agents.SelfReflective do
          workspace = get_field(ctx, :assistant_workspace)
          path = if is_map(workspace), do: Map.get(workspace, :path), else: nil

          context_block <>
            "\n\nAuthoritative selected project: " <>
            (path || "none") <>
            ". Selection scopes task operations; no project files have been loaded."
        else
          context_block
        end

      objective_body =
        if EvoGit.Agent.ContextBuilder.blank?(objective), do: "", else: to_string(objective)

      combined_prompt =
        [
          context_block,
          EvoGit.Agent.ContextBuilder.objective_block(objective_body)
        ]
        |> Enum.reject(&EvoGit.Agent.ContextBuilder.blank?/1)
        |> Enum.join("\n\n---\n\n")

      # Media attachments (images/audio) ride on the ROOT agent's first user
      # message ONLY — the helper gates on `parent_id == nil`. The reflective
      # assistant accepts browser media; other repo-less roles ignore stray opts.
      # This exact value is retained on the state so a mid-run compression
      # can reproduce the same media content parts.
      attachments =
        if not repo_less or agent_module == EvoGit.Agents.SelfReflective,
          do: get_field(ctx, :attachments)

      messages =
        EvoGit.Agent.ContextBuilder.build_initial_messages(
          agent_module.system_prompt(),
          combined_prompt,
          parent_id,
          attachments
        )

      context = ReqLLM.Context.new(messages)
      # Tag initial messages (system + user prompt) with turn 0
      context = EvoGit.Agent.ContextBuilder.tag_context_messages_with_turn(context, 0)
      # The FIRST user turn is the `<context>`/`<objective>` message whose
      # objective IS the task the user submitted, so it is the session's one
      # user-authored turn at start; the `:system` persona (and every
      # harness-injected message appended later) is not. Stamped here, after
      # turn tagging, so `:turn => 0` + `:timestamp` survive the merge
      # (`EvoGit.Agent.MessageMarker`).
      context = EvoGit.Agent.MessageMarker.mark_first_user_authored(context)

      # Load skill schemas hierarchically — only skills enabled in the
      # Context Tree (from root to this agent's node) are available.
      # Skills are read from the agent's WORKTREE (`:repo_path`), not the real
      # repo root, so a skill an agent adds/edits is visible to it immediately
      # and gets committed on its `evogit-agent-*` branch.
      skill_schemas =
        if (agent_module != EvoGit.Agents.SelfReflective and repo_root) && is_binary(repo_root) do
          all_skills = EvoGit.Skills.load_skills(repo_path)
          skill_names = EvoGit.Skills.hierarchical_skill_names(node_path, repo_path)

          all_skills
          |> EvoGit.Skills.filter_skills(skill_names)
          |> EvoGit.Skills.to_tool_schemas()
        else
          []
        end

      max_turns = fetch_field!(ctx, :max_turns)
      depth = fetch_field!(ctx, :depth)

      # `llm_model` / `llm_generation_params` / `llm_context_window` are
      # LOAD-BEARING: the engine's compression step reads them from this struct
      # instead of ETS, so a missing or blank value would silently change
      # behaviour.
      state = %State{
        agent_id: agent_id,
        agent_module: agent_module,
        depth: depth,
        node_path: node_path,
        repo_path: repo_path,
        current_commit: get_field(ctx, :current_commit),
        context: context,
        max_turns: max_turns,
        skill_schemas: skill_schemas,
        foreign_repos: foreign_repos,
        repo_notes: repo_notes,
        parent_id: parent_id,
        repo_less: repo_less,
        vct_point: vct_point,
        linked_roots: linked_roots,
        linked_missing: linked_missing,
        workspace: workspace,
        workspace_view: workspace_view,
        member_worktrees: member_worktrees,
        quality_level: quality_level,
        objective: objective,
        attachments: attachments,
        delegation_level: agent_module.delegation_level(),
        # identity fields the old ETS reads supplied (same scheduler row)
        task_id: fetch_field!(ctx, :task_id),
        context_node: fetch_field!(ctx, :context_node),
        repo_id: fetch_field!(ctx, :repo_id),
        repo_root: repo_root,
        custom_agent_id: get_field(ctx, :custom_agent_id),
        mode: resolve_session_mode(agent_module, ctx, depth),
        archive: fetch_field!(ctx, :archive),
        persistent_state: get_field(ctx, :persistent_state, true) != false,
        worktree: repo_path,
        # DURABLE RUN FACTS: stable for the whole run and persisted on every
        # checkpoint, so a resume rebuilds the worktree base, the branch, the
        # spawn position and the agent spec from them. `spawn_turn`/
        # `spawn_index` are kept only when they are integers: a ROOT agent has
        # no position in a parent's batch, so a missing/garbage value is `nil`
        # rather than a fabricated position.
        branch: get_field(ctx, :branch),
        base_commit: get_field(ctx, :base_commit),
        spawn_turn: integer_or_nil(get_field(ctx, :spawn_turn)),
        spawn_index: integer_or_nil(get_field(ctx, :spawn_index)),
        redispatch: get_field(ctx, :redispatch),
        # conversation fields the old ETS reads supplied (same scheduler row)
        compression_count: fetch_field!(ctx, :compression_count),
        llm_context_window: fetch_field!(ctx, :llm_context_window),
        llm_model: fetch_field!(ctx, :llm_model),
        llm_generation_params: fetch_field!(ctx, :llm_generation_params),
        model_spec: fetch_field!(ctx, :model_spec),
        provider_profile_id: fetch_field!(ctx, :provider_profile_id),
        model_id: fetch_field!(ctx, :model_id),
        model_id_locked: fetch_field!(ctx, :model_id_locked),
        prompt_cache_key: get_field(ctx, :prompt_cache_key),
        # budget fields the old ETS reads supplied (same scheduler row), plus
        # the phase: this state is the RUNNING state of a one-shot exchange.
        max_depth: fetch_field!(ctx, :max_depth),
        max_retries: fetch_field!(ctx, :max_retries),
        phase: :running
      }

      {state, restored?} = maybe_restore_state(state, ctx)
      {:ok, %{state | resume_info: resume_info(ctx, restored?)}}
    end
  end

  # --- transient `:custom_agent_id` scoping ---

  # Scopes the process-dictionary `:custom_agent_id` for the WHOLE duration of
  # one state construction. The ctx value is installed (or the key REMOVED when
  # it is absent/blank, so a stale value can never resolve the WRONG custom
  # definition and a missing id keeps failing loudly) and the previous
  # process-dictionary state is restored on every exit path.
  #
  # `try/after` is justified here: restoring process-dictionary state is cleanup
  # that must run on EVERY exit path, including a raise out of an `agent_module`
  # callback (`EvoGit.Agents.Custom.definition!/0` raises for a missing/unknown
  # id).
  defp with_custom_agent_id(ctx, fun) when is_function(fun, 0) do
    previous = custom_agent_id_pd_state()

    install_custom_agent_id(get_field(ctx, :custom_agent_id))

    try do
      fun.()
    after
      restore_custom_agent_id(previous)
    end
  end

  # A non-blank binary id (the only shape `EvoGit.CustomAgents.get/1` can
  # resolve) always wins over whatever this process held before; anything else
  # removes the key rather than installing a `nil` that would let a stale value
  # masquerade as the selection.
  defp install_custom_agent_id(id) when is_binary(id) do
    if EvoGit.Util.Strings.present?(id) do
      Process.put(@custom_agent_id_key, id)
    else
      Process.delete(@custom_agent_id_key)
    end

    :ok
  end

  defp install_custom_agent_id(_other) do
    Process.delete(@custom_agent_id_key)
    :ok
  end

  # "Previously absent" and "previously present but `nil`" are DIFFERENT states
  # and `Process.get/1` cannot tell them apart, so presence is checked against
  # `Process.get_keys/0`.
  defp custom_agent_id_pd_state do
    if @custom_agent_id_key in Process.get_keys() do
      {:present, Process.get(@custom_agent_id_key)}
    else
      :absent
    end
  end

  defp restore_custom_agent_id(:absent) do
    Process.delete(@custom_agent_id_key)
    :ok
  end

  defp restore_custom_agent_id({:present, value}) do
    Process.put(@custom_agent_id_key, value)
    :ok
  end

  # A CRASH RETRY or a TASK-LEVEL PAUSE RESUME of the SAME agent_id asks the
  # durable store to restore its conversation onto the freshly built state: the
  # persisted transcript is AUTHORITATIVE (it replaces the `[system, user]` pair
  # rebuilt from disk) while identity, worktree, paths, model selection and
  # phase stay FRESH — they belong to THIS run and to its re-created worktree. A
  # missing/corrupt/unavailable row leaves the fresh state untouched and emits
  # ONE warning naming the agent id and the reason (`restored: false` then makes
  # the resume notice state that earlier turns are missing): durable state is an
  # optimisation, never a prerequisite for running.
  @spec maybe_restore_state(%State{}, keyword()) :: {%State{}, boolean() | nil}
  defp maybe_restore_state(%State{} = state, ctx) do
    task_id = get_field(ctx, :task_id)

    if get_field(ctx, :restore_agent_state) == true and state.persistent_state and
         is_binary(task_id) do
      case Persistence.restore(state, task_id, state.agent_id) do
        %State{} = restored ->
          {restored, true}

        {:error, reason} ->
          Logger.warning(
            "Agent #{state.agent_id}: durable state not restored (#{inspect(reason)}); " <>
              "starting fresh"
          )

          {state, false}
      end
    else
      {state, nil}
    end
  end

  # TRANSIENT crash-resume / pause-resume provenance (never persisted — it
  # describes THIS dispatch, not the conversation): `EvoGit.Agent.Resume` is its
  # only consumer. `nil` means "not a resume", so no repair and no notice ever
  # run for a fresh run. Every fact except `restore_agent_state`/`restored` comes
  # from the scheduler's retry/resume plumbing, so an absent key is NORMAL
  # (`nil`) and each notice sentence degrades to silence rather than inventing a
  # fact.
  #
  # `:resume_kind` selects the narration: `nil` (the crash-retry path, which
  # never sets the key) means the existing repair + `[RESUME]` notice;
  # `:clean_pause` / `:dirty_pause` mean a TASK-LEVEL PAUSE RESUME (see
  # `docs/task-pause.md` §6) — a clean pause restores the conversation with NO
  # repair, a dirty pause keeps the crash-repair wording.
  defp resume_info(_ctx, nil), do: nil

  defp resume_info(ctx, restored?) do
    %{
      restore_agent_state: true,
      restored: restored?,
      resume_kind: resume_kind(ctx),
      retries: get_field(ctx, :retries),
      retry_reason: get_field(ctx, :retry_reason),
      worktree_resume_from: get_field(ctx, :worktree_resume_from)
    }
  end

  # Only the two task-level pause kinds are carried; any other ctx value (a
  # crash retry carries none) is `nil`, so narration can never be flipped by a
  # malformed value.
  defp resume_kind(ctx) do
    case get_field(ctx, :resume_kind) do
      kind when kind in [:clean_pause, :dirty_pause] -> kind
      _other -> nil
    end
  end

  # --- mode resolution ---

  # The ONE mode-resolution rule (v1):
  #
  #   1. the role's own `session_mode/0` callback is the DEFAULT (`:oneshot` for
  #      every existing agent, since the macro's default is `:oneshot`);
  #   2. the ctx `:session_mode` option OVERRIDES it — an atom `:oneshot` /
  #      `:interactive`, or the string `"oneshot"` / `"interactive"`; any other
  #      value is IGNORED (the callback's answer stands), so a typo can never
  #      silently flip a role's semantics;
  #   3. DEPTH wins over both: a subagent is ALWAYS `:oneshot` in v1, because the
  #      subagent barrier is an exact-count barrier that a child living across
  #      exchanges could never satisfy.
  #
  # Nothing is rescued: `session_mode/0` is a plain callback, callable from any
  # process.
  defp resolve_session_mode(agent_module, ctx, depth) do
    requested =
      case get_field(ctx, :session_mode) do
        :interactive -> :interactive
        "interactive" -> :interactive
        :oneshot -> :oneshot
        "oneshot" -> :oneshot
        _other -> agent_module.session_mode()
      end

    if depth != 0, do: :oneshot, else: requested
  end

  # --- derived per-process projection ---

  # The scheduler's `dispatch_ctx` keyword list (Runner path).
  #
  # `repo_less` ALWAYS WINS for the RUN LOCATION and for the workspace
  # PROVISIONING facts: a repo-less session runs in its repo-less path (the
  # workspace's PHYSICAL directory for the READ-ONLY, workspace-scoped shape)
  # and carries no view directory, member worktrees or primary member worktree,
  # because this shape creates none. The workspace FACTS stay installed for the
  # prompt section and the context anchor.
  defp process_context(source) when is_list(source) do
    spec = fetch_field!(source, :spec)
    repo_root = fetch_field!(source, :repo_root)
    repo_less = get_field(source, :repo_less) == true
    repo_less_path = get_field(source, :repo_less_repo_path) || repo_root
    worktree_path = get_field(source, :worktree_path)
    workspace = workspace_run_facts(source)

    member_worktrees = get_field(source, :member_worktrees) || %{}

    {workspace_view, member_worktrees, workspace_primary_worktree} =
      workspace_provisioning(
        repo_less,
        {get_field(source, :workspace_view), member_worktrees,
         get_field(source, :workspace_primary_worktree) ||
           primary_member_worktree(workspace, member_worktrees)}
      )

    {repo_path, genesis_repo_root} =
      cond do
        repo_less ->
          {repo_less_path, repo_less_path}

        workspace != nil ->
          # A workspace run that is NOT repo-less: its cwd is its VIEW directory
          # and its framework root is the VCT root, so nothing is written inside a
          # member repository.
          path = workspace_view || worktree_path
          {path, framework_repo_root(path)}

        true ->
          {worktree_path, repo_root}
      end

    %{
      agent_id: fetch_field!(source, :agent_id),
      depth: fetch_field!(source, :depth),
      repo_id: fetch_field!(source, :repo_id),
      repo_path: repo_path,
      genesis_repo_root: genesis_repo_root,
      repo_less: repo_less,
      vct_point: location_fact(source, :vct_point),
      linked_roots: location_fact(source, :linked_roots) || [],
      linked_missing: location_fact(source, :linked_missing) || [],
      workspace: workspace,
      workspace_view: workspace != nil && workspace_view,
      member_worktrees: member_worktrees,
      workspace_primary_worktree: workspace_primary_worktree,
      foreign_repos: spec.foreign_repos || [],
      custom_agent_id: Keyword.get(spec.opts, :custom_agent_id),
      attachments: Keyword.get(spec.opts, :attachments),
      quality_level: Keyword.get(spec.opts, :quality_level),
      task_id: fetch_field!(source, :meta).task_id
    }
  end

  # A `%EvoGit.Agent.State{}` (session-worker path) — every value derived from
  # the struct, because the worker starts with an empty process dictionary. A
  # workspace run that is NOT repo-less keeps its VIEW directory as `:repo_path`
  # and the VCT root as `:genesis_repo_root`, and re-installs the workspace
  # facts, so a fresh exchange (or a subagent start) can never lose them. A
  # repo-less session ALWAYS WINS: it runs at its repo-less path and installs no
  # view directory or member worktrees (the READ-ONLY workspace-scoped shape),
  # while its workspace facts still ride along.
  defp process_context(%State{} = state) do
    repo_less = state.repo_less == true
    workspace = if workspace_run?(state.workspace), do: state.workspace, else: nil

    {workspace_view, member_worktrees, workspace_primary_worktree} =
      workspace_provisioning(
        repo_less,
        {state.workspace_view, state.member_worktrees || %{},
         primary_member_worktree(workspace, state.member_worktrees || %{})}
      )

    genesis_repo_root =
      cond do
        repo_less -> state.repo_path
        workspace != nil -> framework_repo_root(state.repo_path)
        true -> state.repo_root
      end

    %{
      agent_id: state.agent_id,
      depth: state.depth,
      repo_id: state.repo_id,
      repo_path: state.repo_path,
      genesis_repo_root: genesis_repo_root,
      repo_less: repo_less,
      vct_point: state.vct_point,
      linked_roots: state.linked_roots || [],
      linked_missing: state.linked_missing || [],
      workspace: workspace,
      workspace_view: workspace && workspace_view,
      member_worktrees: member_worktrees,
      workspace_primary_worktree: workspace_primary_worktree,
      foreign_repos: state.foreign_repos || [],
      custom_agent_id: state.custom_agent_id,
      attachments: state.attachments,
      quality_level: state.quality_level,
      task_id: state.task_id
    }
  end

  # The started-at stamp `bind_worktree/2` already installed in THIS process is
  # reused; a fresh exchange worker (empty dictionary) stamps its own.
  defp started_at do
    Process.get(:evogit_started_at) || DateTime.utc_now() |> DateTime.to_iso8601()
  end

  defp meta_task_id(ctx), do: fetch_field!(ctx, :meta).task_id

  # A VCT location fact, resolved from the ctx itself when present (the
  # dispatch ctx carries `:vct_point`), else from the ctx's own
  # `%EvoGit.AgentSpec{}` opts — the shape the root spec and every child spec
  # carry (`:vct_point`, `:linked_roots`, `:linked_missing`). Absent everywhere
  # reads as `nil`, which is the ordinary-agent value.
  defp location_fact(ctx, key) do
    case get_field(ctx, key) do
      nil -> spec_opt(ctx, key)
      value -> value
    end
  end

  defp spec_opt(ctx, key) do
    case get_field(ctx, :spec) do
      %{opts: opts} when is_list(opts) -> Keyword.get(opts, key)
      _absent -> nil
    end
  end

  # The absolute node path used for the start existence check.
  #
  # For an ordinary agent it is simply `repo_path + node_path`. A WORKSPACE run
  # lives in its VIEW directory: a node path starting with a member id resolves
  # directly through that member's symlink, while a child scoped to ONE member
  # carries the path relative to that member (its prefix stripped), so the check
  # also tries the view's single member symlink.
  defp node_full_path(repo_path, node_path, workspace) do
    direct = Path.join(repo_path, node_path)

    cond do
      not workspace_run?(workspace) -> direct
      File.exists?(direct) -> direct
      true -> workspace_member_full_path(repo_path, node_path, workspace) || direct
    end
  end

  defp workspace_member_full_path(repo_path, node_path, workspace) do
    case workspace_member_ids(workspace) do
      [member_id] -> Path.join([repo_path, member_id, node_path])
      _several_or_none -> nil
    end
  end

  defp workspace_member_ids(workspace) do
    case Map.get(workspace, "members") do
      members when is_list(members) ->
        members
        |> Enum.filter(&is_map/1)
        |> Enum.flat_map(fn member ->
          case Map.get(member, "id") do
            id when is_binary(id) and id != "" -> [id]
            _absent -> []
          end
        end)

      _absent ->
        []
    end
  end

  # --- plain-data field accessors (keyword list OR map/struct source) ---

  defp fetch_field!(source, key) when is_list(source), do: Keyword.fetch!(source, key)
  defp fetch_field!(source, key), do: Map.fetch!(source, key)

  defp get_field(source, key, default \\ nil)
  defp get_field(source, key, default) when is_list(source), do: Keyword.get(source, key, default)
  defp get_field(source, key, default), do: Map.get(source, key, default)

  # A durable spawn position is meaningful only as an integer; anything else
  # (absent, `nil`, a stray string) reads as "no position".
  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_value), do: nil
end
