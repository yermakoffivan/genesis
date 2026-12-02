defmodule EvoGit.AgentScheduler.SessionOpts do
  @moduledoc """
  Pure `keyword() -> {:ok, %EvoGit.AgentSpec{}} | {:error, term()}` builder for
  `EvoGit.AgentScheduler.start_session/1`.

  The scheduler's `start_session/1` accepts EITHER a ready `%AgentSpec{}` or a
  plain keyword list; this module owns the second form so the interactive
  entry point does not need the full runtime phase plumbing (a deliberate
  subset of `EvoGit.Runtime.SelfReflective.build_spec/2`, which is the model
  for the model-selection handling here).

  ## Accepted keys

  Required:

  - `:agent_module` — the module implementing `use EvoGit.Agent`
  - `:objective` — the initial user message (binary)

  Optional:

  - `:path` — absolute path of a git repo to run in. It is loaded as a
    `%EvoGit.Core.ContextNode{}` at `:node_path` and anchored on a
    `%EvoGit.Core.PhyloGraphNode{}` at the repo's current HEAD. `nil`/`""`/
    absent means REPO-LESS: the node keeps a `"[system]"` repo placeholder,
    `phylo_node` is `nil` and the spec opts carry `repo_less: true`. A binary
    starting with `"vct:"` is a VCT POINT and is resolved ONCE at build time
    (see § A VCT point as `:path`).
  - `:repo_less` — no worktree; with `:path` the context tree is loaded from
    that directory, without it the node keeps the `[system]` placeholder. A
    truthy value wins over `:path` being set, so "repo-less but context-tree
    backed" (the `EvoGit.Runtime.SelfReflective.build_spec/2` shape) is
    expressible: no `%PhyloGraphNode{}`, no worktree, `repo_less: true` in the
    spec opts.
  - `:node_path` — in-repo relative path inside the context tree (default `"./"`)
  - `:task_id`, `:model_id`, `:model_spec`, `:archive`, `:attachments`,
    `:quality_level`, `:persistent_state`, `:repo_notes`, `:notify`,
    `:session_mode` — forwarded into the spec opts verbatim (model
    selection is normalized through
    `EvoGit.Runtime.Helpers.normalize_model_selection_opts/1`, exactly like the
    self-reflective builder, so an explicit `:model_spec` wins over a legacy
    `:model_id` and locks the selection). `:persistent_state` is the boolean
    durability flag (default `true`; `false` opts the whole task out of the
    durable per-agent checkpoints kept in `agent_state.sqlite`).

  `:depth` / `:parent_id` are accepted ONLY as `0` / `nil`: interactive
  sessions are root-only in v1 (a subagent that lives across exchanges never
  satisfies the parent's exact-count subagent barrier).

  Two keys are RUNTIME-ONLY locators read under the atom AND the string
  spelling (a decoded persisted opts row is string-keyed): `:repo_path` (a
  workspace's physical directory, which the context node already names) is
  always consumed, and `:workspace_bases` (the per-member starting commits a
  continued workspace run seeds from) is dropped for every non-workspace shape
  and RE-ADDED as a spec opt for a WRITABLE WORKSPACE run, because
  `EvoGit.AgentScheduler.WorkspaceWorktrees.ensure_all/5` bases each member
  worktree on the seeded commit that resolves in that member repository. It is
  never persisted on the task row. `:workspace` is deliberately NOT among them:
  it is the workspace FACTS a workspace run carries.

  ## A VCT point as `:path`

  A `:path` whose value starts with `"vct:"` is a Virtual Context Tree point,
  resolved ONCE here with `EvoGit.VCT.executable_location/1` — never per
  message. The resolved OS path and the CANONICAL point go into the spec; the
  supplied point never does. Three point classes:

  - A WORKSPACE point (`vct:///workspaces/<slug>`) is a WORKSPACE RUN
    (`docs/workspace-model.md` §3): the members are writable and the session
    works one level above them. Its workspace facts are loaded ONCE here
    (`EvoGit.VCT.workspace_entries/2`, retried through
    `EvoGit.VCT.workspace_for_path/1`) and normalized with
    `EvoGit.Core.Workspace.from_entry/1`; the context node is loaded at the
    workspace's PHYSICAL directory and `phylo_node` is `nil`.
    At dispatch each agent of the run gets its OWN git worktree of the VCT root
    repository, and its cwd becomes that worktree's `workspaces/<slug>`
    directory (one directory symlink per reached member plus the workspace's own
    `CONTEXT.md`), so the workspace directory lives inside the agent's own
    VCT-root worktree.
    The writable shape carries `:workspace` (the STRING-keyed map),
    `:workspace_point` and `:vct_point` (both the canonical point), and
    `:persistent_state` is FORCED `false`: a workspace run owns one worktree per
    member, so there is no single restorable run (the same rule
    `EvoGit.TaskRegistry.RuntimeOpts.admit_persistent_state/1` applies).
    With `:repo_less` the SAME facts build the READ-ONLY workspace-scoped
    assistant shape instead (`repo_less: true`, `repo_id: "primary"`, no phylo
    node, no worktree), which reads the members through the workspace
    directory's symlinks and leaves `:persistent_state` at the caller's value.
    A workspace with no RESOLVED member, and one with no usable physical path,
    is not executable: both answer the ONE refusal below.
  - A PROJECT or RESERVED point resolves to the OS path it binds and builds an
    ORDINARY repo session in that target (`build_repo_spec/6`), with
    `:vct_point` forwarded so the prompt teaching section names the containing
    point. A target that is not a git repository keeps the usual `{:error,
    {:invalid_session_opts, {:not_a_git_repo, os_path, reason}}}` refusal.
  - An unresolvable point (no link row, an unparseable `vct:` binary, a dead
    VCT server, a zero-member workspace) is refused ONCE here as `{:error,
    {:invalid_session_opts, {:vct_link_unresolvable, point}}}` — the ONE shape,
    where `point` is the supplied `:path` binary.

  Every rejected input answers `{:error, {:invalid_session_opts, detail}}` (or
  `{:error, {:interactive_root_only, message}}` / `{:error,
  {:unsupported_session_mode, value}}`) — this module never raises on caller
  input.
  """

  require Logger

  alias EvoGit.AgentSpec
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Core.Workspace
  alias EvoGit.Runtime.Helpers

  # Keys consumed here (never forwarded into the spec opts).
  @consumed_keys [:agent_module, :objective, :path, :node_path, :depth, :parent_id]

  # RUNTIME-ONLY locator keys a runner consumes before it builds a session: the
  # workspace's physical directory (`:repo_path`) and the per-member starting
  # commits (`:workspace_bases`, `%{member_id => base_sha}`). Both spellings are
  # dropped from the general spec-opts pipeline — a decoded persisted row is
  # string-keyed — and the writable WORKSPACE shape re-adds ONLY the seed map
  # (canonical atom key), since its member worktrees are based on it.
  # `:workspace` is NOT in this list: it is the workspace FACTS a workspace run
  # needs.
  @runtime_only_keys [:repo_path, :workspace_bases]

  # The sched-meta table the scheduler's `@sched_table` names; `idle_sessions/0`
  # guards on `:ets.whereis/1` because that read is a cheap PUBLIC ETS read.
  @sched_table :evogit_sched_meta

  @session_modes %{
    "interactive" => :interactive,
    "oneshot" => :oneshot,
    interactive: :interactive,
    oneshot: :oneshot
  }

  @doc """
  Builds the `%EvoGit.AgentSpec{}` for an interactive (or explicitly one-shot)
  session from a keyword list. Returns `{:ok, spec}` or a descriptive error.
  """
  @spec build(keyword()) :: {:ok, AgentSpec.t()} | {:error, term()}
  def build(opts) when is_list(opts) do
    with {:ok, agent_module} <- fetch_agent_module(opts),
         {:ok, objective} <- fetch_objective(opts),
         {:ok, node_path} <- fetch_node_path(opts),
         :ok <- validate_root_only(opts),
         {:ok, mode} <- fetch_session_mode(opts),
         {:ok, location} <- resolve_location(opts) do
      # `build_spec/6` PROPAGATES: every arm answers `{:ok, %AgentSpec{}}` or
      # `{:error, reason}`, so a failing repo/repo-less build is an error here
      # instead of being nested inside a success tuple.
      build_spec(agent_module, objective, node_path, mode, opts, location)
    end
  end

  def build(other), do: {:error, {:invalid_session_opts, {:not_a_keyword_list, other}}}

  @doc """
  Reads and normalizes an explicit `:session_mode` value. `nil` (absent) means
  "not specified" and is returned as `nil`.
  """
  @spec fetch_session_mode(keyword()) :: {:ok, :oneshot | :interactive | nil} | {:error, term()}
  def fetch_session_mode(opts) when is_list(opts) do
    case Keyword.get(opts, :session_mode) do
      nil -> {:ok, nil}
      mode -> normalize_mode(mode)
    end
  end

  @doc """
  Normalizes one explicit session-mode value (atom or string form). Unknown
  values answer `{:error, {:unsupported_session_mode, value}}`.
  """
  @spec normalize_mode(term()) :: {:ok, :oneshot | :interactive} | {:error, term()}
  def normalize_mode(mode) when is_atom(mode) or is_binary(mode) do
    case Map.fetch(@session_modes, mode) do
      {:ok, normalized} -> {:ok, normalized}
      :error -> {:error, {:unsupported_session_mode, mode}}
    end
  end

  def normalize_mode(mode), do: {:error, {:unsupported_session_mode, mode}}

  # --- required/validated keys ---

  defp fetch_agent_module(opts) do
    case Keyword.get(opts, :agent_module) do
      module when is_atom(module) and not is_nil(module) -> {:ok, module}
      other -> {:error, {:invalid_session_opts, {:invalid_agent_module, other}}}
    end
  end

  defp fetch_objective(opts) do
    case Keyword.get(opts, :objective) do
      objective when is_binary(objective) -> {:ok, objective}
      other -> {:error, {:invalid_session_opts, {:invalid_objective, other}}}
    end
  end

  defp fetch_node_path(opts) do
    case Keyword.get(opts, :node_path, "./") do
      node_path when is_binary(node_path) ->
        # `ContextNode.load/2` (via `normalize_relpath/1`) RAISES on an absolute
        # path, so a caller error is answered here instead of raised deep in
        # the loader.
        if EvoGit.Platform.absolute_path?(node_path) do
          {:error, {:invalid_session_opts, {:absolute_node_path, node_path}}}
        else
          {:ok, node_path}
        end

      other ->
        {:error, {:invalid_session_opts, {:invalid_node_path, other}}}
    end
  end

  # Interactive sessions are root-only in v1: the subagent barrier is an exact
  # count, which a child that lives across exchanges would never satisfy.
  defp validate_root_only(opts) do
    depth = Keyword.get(opts, :depth)
    parent_id = Keyword.get(opts, :parent_id)

    cond do
      depth not in [nil, 0] ->
        {:error,
         {:interactive_root_only,
          "interactive sessions are root-only (depth must be 0 or absent, got: #{inspect(depth)})"}}

      not is_nil(parent_id) ->
        {:error,
         {:interactive_root_only,
          "interactive sessions are root-only (parent_id must be absent, got: #{inspect(parent_id)})"}}

      true ->
        :ok
    end
  end

  # --- spec assembly ---

  # The ONE point resolution, run at BUILD time so a session never re-resolves
  # per message: a `vct:` `:path` is resolved through the VCT, anything else is
  # a plain directory path.
  defp resolve_location(opts) do
    case Keyword.get(opts, :path) do
      path when is_binary(path) ->
        cond do
          path == "" -> {:ok, {:plain, nil}}
          String.starts_with?(path, "vct:") -> resolve_point(path)
          true -> {:ok, {:plain, path}}
        end

      _blank ->
        {:ok, {:plain, nil}}
    end
  end

  defp resolve_point(point) do
    case EvoGit.VCT.executable_location(point) do
      # A WORKSPACE point is a workspace RUN (`docs/workspace-model.md` §3): its
      # members are writable and its root agent works one level above them. Its
      # facts are loaded ONCE here, so `build_spec/6` only assembles the spec.
      {:ok, %{point: canonical, path: os_path, workspace?: true}} ->
        resolve_workspace_point(point, canonical, os_path)

      {:ok, %{point: canonical, path: os_path, workspace?: false}} ->
        {:ok, {:repo, os_path, canonical}}

      {:error, :vct_link_unresolvable} ->
        {:error, {:invalid_session_opts, {:vct_link_unresolvable, point}}}
    end
  end

  # The workspace facts, read from the ONE batched workspace read. A point the
  # single-workspace form does not know is retried through
  # `workspace_for_path/1` (the "which workspace owns this point/path" read), so
  # a caller-supplied spelling that only the ownership index knows still
  # resolves — the SAME two-step `EvoGit.TaskRegistry.RuntimeOpts` uses.
  defp resolve_workspace_point(point, canonical, os_path) do
    case workspace_entry(point) do
      {:ok, entry} ->
        workspace = entry |> Workspace.from_entry() |> put_canonical_workspace_point(canonical)

        # A workspace with no RESOLVED member has nothing to execute in, and one
        # with no usable physical path has nowhere to execute: both are the ONE
        # refusal, because such a point is equally not executable.
        case {workspace.members, workspace_path(workspace, os_path)} do
          {[_member | _rest], path} when is_binary(path) ->
            {:ok, {:workspace, %{workspace | path: path}}}

          _unresolvable ->
            {:error, {:invalid_session_opts, {:vct_link_unresolvable, point}}}
        end

      {:error, _reason} ->
        {:error, {:invalid_session_opts, {:vct_link_unresolvable, point}}}
    end
  end

  defp workspace_entry(point) do
    case EvoGit.VCT.workspace_entries(point, []) do
      {:ok, entry} when is_map(entry) and map_size(entry) > 0 -> {:ok, entry}
      {:error, :not_found} -> EvoGit.VCT.workspace_for_path(point)
      {:error, reason} -> {:error, reason}
      _not_found -> {:error, :not_found}
    end
  end

  # The location resolver's spelling is authoritative: it fills an entry whose
  # point came back blank, while a non-blank entry point is already canonical.
  defp put_canonical_workspace_point(%Workspace{point: point} = workspace, canonical)
       when point in [nil, ""],
       do: %{workspace | point: canonical}

  defp put_canonical_workspace_point(workspace, _canonical), do: workspace

  # The directory the workspace session executes in — the ONE derivation the
  # whole scheduler shares: `WorkspaceDispatch.repo_root/2`, where the
  # workspace's own (resolved) `path` wins and the location resolver's physical
  # `os_path` is the fallback.
  defp workspace_path(workspace, os_path),
    do:
      EvoGit.AgentScheduler.WorkspaceDispatch.repo_root(workspace, %{
        context_node: %{repo: os_path}
      })

  # Every arm answers `{:ok, %AgentSpec{}}` or `{:error, reason}` (never a bare
  # spec), so an unwrapped error can never surface as a success.
  defp build_spec(agent_module, objective, node_path, mode, opts, location) do
    case location do
      # A WORKSPACE point: the one-shot workspace-run shape, or — with
      # `:repo_less` — the read-only workspace-scoped assistant shape.
      {:workspace, %Workspace{} = workspace} ->
        if Keyword.get(opts, :repo_less) do
          build_workspace_repo_less_spec(
            agent_module,
            objective,
            node_path,
            mode,
            opts,
            workspace
          )
        else
          build_workspace_spec(agent_module, objective, node_path, mode, opts, workspace)
        end

      # A project/reserved point: an ordinary repo session in its OS target,
      # carrying the canonical point. `:repo_less` keeps today's precedence.
      {:repo, os_path, canonical} ->
        point_opts = put_canonical_point(opts, canonical)

        if Keyword.get(opts, :repo_less) do
          build_repo_less_spec(agent_module, objective, node_path, mode, point_opts, os_path)
        else
          build_repo_spec(agent_module, objective, node_path, mode, point_opts, os_path)
        end

      # An ordinary binary path or a blank/absent one: byte-identical to before.
      {:plain, path} ->
        cond do
          # `:repo_less` wins over a set `:path`: no worktree and no phylo
          # node, while the context tree is still loaded from that directory.
          Keyword.get(opts, :repo_less) ->
            build_repo_less_spec(agent_module, objective, node_path, mode, opts, path)

          is_binary(path) ->
            build_repo_spec(agent_module, objective, node_path, mode, opts, path)

          true ->
            # Repo-less (Assistant) shape — no phylo node, no worktree.
            build_repo_less_spec(agent_module, objective, node_path, mode, opts, nil)
        end
    end
  end

  # Atom AND string key (a decoded persisted row is string-keyed); `List` works
  # with any key term where `Keyword` insists on atoms.
  defp delete_option(opts, key) do
    opts |> List.keydelete(key, 0) |> List.keydelete(to_string(key), 0)
  end

  # The canonical point replaces whatever spelling the caller supplied (a
  # resolved point is authoritative and always the link row's spelling).
  defp put_canonical_point(opts, canonical) do
    opts
    |> delete_option(:vct_point)
    |> Keyword.put(:vct_point, canonical)
  end

  # The blank/absent `:path` keeps the `"[system]"` repo placeholder; with a
  # path the context tree loads from that directory (repo-less, still backed by
  # a real context tree).
  defp build_repo_less_spec(agent_module, objective, node_path, mode, opts, path) do
    context_node = ContextNode.load(node_path, path || "[system]")

    spec_opts =
      opts
      |> spec_opts(mode)
      |> Keyword.delete(:repo_less)
      |> Keyword.put(:repo_less, true)

    {:ok, AgentSpec.new(context_node, nil, agent_module, objective, spec_opts)}
  end

  defp build_repo_spec(agent_module, objective, node_path, mode, opts, path) do
    case PhyloGraphNode.current_head(path) do
      {:ok, head_sha} ->
        {:ok,
         AgentSpec.new(
           ContextNode.load(node_path, path),
           PhyloGraphNode.new(path, head_sha),
           agent_module,
           objective,
           spec_opts(opts, mode)
         )}

      {:error, reason} ->
        {:error, {:invalid_session_opts, {:not_a_git_repo, path, reason}}}
    end
  end

  # The WRITABLE workspace shape — the SAME one a one-shot workspace run uses:
  # the context node sits at the workspace's PHYSICAL directory (so a relative
  # `./<member-id>/…` path traverses the materialized member symlinks), there is
  # no phylo node, and the workspace facts ride the spec opts for the dispatch,
  # which computes the per-member worktrees and the agent's VCT-root worktree
  # workspace directory itself.
  # Persistence is FORCED off: a workspace run owns one worktree per member, so
  # it has no single restorable run.
  defp build_workspace_spec(agent_module, objective, node_path, mode, opts, workspace) do
    spec_opts =
      opts
      |> spec_opts(mode)
      |> delete_option(:repo_less)
      |> delete_option(:member_worktrees)
      |> delete_option(:workspace_dir)
      |> put_workspace_facts(workspace)
      |> put_workspace_bases(opts)
      |> Keyword.put(:persistent_state, false)

    {:ok,
     AgentSpec.new(
       ContextNode.load(node_path, workspace.path),
       nil,
       agent_module,
       objective,
       spec_opts
     )}
  end

  # The READ-ONLY workspace-scoped shape: a repo-less assistant whose context
  # tree is still the workspace's physical directory, so its reads land in the
  # real member repositories through the symlinks. It is NOT a workspace RUN, so
  # `:persistent_state` keeps the caller's value and no
  # workspace-directory/member-worktree facts are installed.
  defp build_workspace_repo_less_spec(agent_module, objective, node_path, mode, opts, workspace) do
    spec_opts =
      opts
      |> spec_opts(mode)
      |> delete_option(:repo_less)
      |> Keyword.put(:repo_less, true)
      |> delete_option(:repo_id)
      |> Keyword.put(:repo_id, "primary")
      |> delete_option(:member_worktrees)
      |> delete_option(:workspace_dir)
      |> put_workspace_facts(workspace)

    {:ok,
     AgentSpec.new(
       ContextNode.load(node_path, workspace.path),
       nil,
       agent_module,
       objective,
       spec_opts
     )}
  end

  # The workspace facts, under both spellings replaced by the canonical ones.
  defp put_workspace_facts(opts, %Workspace{} = workspace) do
    opts
    |> delete_option(:workspace)
    |> Keyword.put(:workspace, Workspace.to_map(workspace))
    |> delete_option(:workspace_point)
    |> Keyword.put(:workspace_point, workspace.point)
    |> put_canonical_point(workspace.point)
  end

  # Forwarded spec opts: the caller's keys minus the ones consumed here, with
  # model selection normalized through the SAME helper the runtime phases use
  # (an explicit :model_spec wins over a legacy :model_id and forces the lock).
  defp spec_opts(opts, mode) do
    opts
    |> Keyword.drop(@consumed_keys)
    |> drop_runtime_only_keys()
    |> Keyword.delete(:session_mode)
    |> Helpers.normalize_model_selection_opts()
    |> maybe_put_mode(mode)
  end

  # Consumed by the RUNNER, never by a session: dropped under both spellings.
  defp drop_runtime_only_keys(opts) do
    Enum.reduce(@runtime_only_keys, opts, fn key, acc -> delete_option(acc, key) end)
  end

  # The per-member SEED map a continued/merge workspace run carries is the ONE
  # runtime-only key a WRITABLE WORKSPACE spec must forward: its member
  # worktrees are based on it. Canonicalized to the atom key; absent/nil leaves
  # the opts untouched.
  defp put_workspace_bases(spec_opts, opts) do
    case workspace_bases_opt(opts) do
      %{} = bases -> Keyword.put(spec_opts, :workspace_bases, bases)
      _absent -> spec_opts
    end
  end

  defp workspace_bases_opt(opts) do
    case Keyword.get(opts, :workspace_bases) do
      nil ->
        case List.keyfind(opts, "workspace_bases", 0) do
          {"workspace_bases", bases} -> bases
          _absent -> nil
        end

      bases ->
        bases
    end
  end

  defp maybe_put_mode(opts, nil), do: opts
  defp maybe_put_mode(opts, mode), do: Keyword.put(opts, :session_mode, mode)

  # --- scheduler-side session bookkeeping ---
  #
  # Called from `EvoGit.AgentScheduler`'s client functions / `handle_call`s and
  # kept here so the hub module stays a hub. They are NOT pure (they read and
  # write the scheduler's ETS mirror, broadcast the roster and cast to the task
  # registry), but each one is TOTAL: a missing table, registry or row degrades
  # to its documented default instead of raising.

  @doc """
  Forces `session_mode: :interactive` into a ready spec's opts.

  `EvoGit.AgentScheduler.start_session/1` is the interactive entry point, so the
  mode always wins over whatever the caller put there. Returns `{:ok, spec}`.
  """
  @spec force_interactive(AgentSpec.t()) :: {:ok, AgentSpec.t()}
  def force_interactive(%AgentSpec{} = spec) do
    {:ok, %{spec | opts: Keyword.put(spec.opts || [], :session_mode, :interactive)}}
  end

  @doc """
  Every `:awaiting_input` agent as `%{agent_id, task_id, session_pid,
  task_number, mode}` (see `EvoGit.AgentScheduler.list_awaiting_input/0`).

  A cheap public ETS read — no scheduler call — answering `[]` when nothing is
  idle or the sched-meta table is absent.
  """
  @spec idle_sessions() :: [
          %{
            agent_id: pos_integer(),
            task_id: String.t() | nil,
            session_pid: pid() | nil,
            task_number: pos_integer() | nil,
            mode: EvoGit.AgentScheduler.SchedMeta.mode()
          }
        ]
  def idle_sessions do
    case :ets.whereis(@sched_table) do
      :undefined ->
        []

      _tid ->
        for {agent_id, %SchedMeta{status: :awaiting_input} = meta} <- Store.list_sched_meta() do
          %{
            agent_id: agent_id,
            task_id: meta.task_id,
            session_pid: meta.session_pid,
            task_number: meta.task_number,
            mode: meta.mode
          }
        end
    end
  end

  @doc """
  The ONE staleness admission for session signals (`:agent_session_yield` /
  `:agent_session_resumed`), mirroring the session-RESULT rule: a signal is
  admitted when the agent still has no recorded session pid (already recycled,
  or being retried) or when the sender IS its current session.
  """
  @spec admit_signal(pos_integer(), pid()) ::
          {:ok, SchedMeta.t()} | {:stale, pid() | nil} | :unknown
  def admit_signal(agent_id, session_pid) do
    case Store.get_sched_meta(agent_id) do
      {:ok, %SchedMeta{session_pid: nil} = meta} -> {:ok, meta}
      {:ok, %SchedMeta{session_pid: ^session_pid} = meta} -> {:ok, meta}
      {:ok, %SchedMeta{session_pid: other}} -> {:stale, other}
      :error -> :unknown
    end
  end

  @doc """
  Best-effort task-row status flip for an idle/resumed session.

  It is a CAST to `EvoGit.TaskRegistry`, so a missing or restarting registry is
  a silent no-op — no rescue is needed or wanted, and the scheduler never blocks
  on it. A session without a task id skips it.
  """
  @spec update_task_status(String.t() | nil, atom()) :: :ok
  def update_task_status(task_id, status) when is_binary(task_id) do
    EvoGit.TaskRegistry.update_task_status(task_id, status)
  end

  def update_task_status(_task_id, _status), do: :ok

  @doc """
  Mirrors the session MODE onto the freshly registered `SchedMeta` row, which
  defaults to `:oneshot`. The mode is derived from the spec opts
  `start_session/1` already forced, and is what `idle_sessions/0` reports.
  """
  @spec mark_mode(EvoGit.AgentScheduler.State.t(), pos_integer(), AgentSpec.t()) ::
          EvoGit.AgentScheduler.State.t()
  def mark_mode(state, agent_id, %AgentSpec{opts: opts}) do
    mode =
      case fetch_session_mode(opts || []) do
        {:ok, :interactive} -> :interactive
        _other -> :oneshot
      end

    case Store.get_sched_meta(agent_id) do
      {:ok, %SchedMeta{mode: ^mode}} ->
        state

      {:ok, %SchedMeta{} = meta} ->
        Store.put_sched_meta(agent_id, %{meta | mode: mode})
        state

      :error ->
        state
    end
  end

  @doc false
  def log_stale_signal(status, agent_id, session_pid, other) do
    Logger.debug(
      "AgentScheduler: ignoring session signal #{inspect(status)} from stale session " <>
        "#{inspect(session_pid)} for agent #{agent_id} (current: #{inspect(other)})"
    )
  end

  @doc false
  def log_unknown_signal(status, agent_id, session_pid) do
    Logger.debug(
      "AgentScheduler: ignoring session signal #{inspect(status)} for unknown agent " <>
        "#{inspect(agent_id)} from #{inspect(session_pid)}"
    )
  end
end
