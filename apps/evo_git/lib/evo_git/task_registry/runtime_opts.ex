defmodule EvoGit.TaskRegistry.RuntimeOpts do
  @moduledoc """
  Runtime options builder for `EvoGit.TaskRegistry`.

  Builds the `runtime_opts` keyword list passed to `EvoGit.Runtime.*` modules
  when executing genesis, evolve, or skill extraction tasks, and owns the four
  task-option admissions (`:path` — including the resolution of a `vct:///…`
  point into the OS path its task runs in, through the ONE shared
  `EvoGit.VCT.executable_location/1` —, `:model_spec` / legacy `:model_id`,
  the optional `:session_mode` driver selection, and the optional
  `:persistent_state` per-agent-state opt-out).
  """

  # The task-opt keys that carry a resumed ROOT run's durable facts from the
  # persisted roster row to the scheduler (see `put_resume_facts/2`). ONE list,
  # shared with `EvoGit.Runtime.Helpers` through `resume_fact_keys/0`, so the
  # runtime-opts builder and the agent-spec forwarder can never diverge.
  @resume_fact_keys [
    :pause_commit,
    :resume_agent_id,
    :resume_current_commit,
    :resume_branch,
    :resume_anchor_ref
  ]

  @doc """
  The task-opt keys a pause resume carries: `:pause_commit` (the ROOT run's
  worktree checkpoint), `:resume_agent_id` (the persisted root `agent_id` the
  resumed run registers under) and `:resume_current_commit` / `:resume_branch` /
  `:resume_anchor_ref` (the root's own newest commit, branch and anchoring ref).

  PRESENCE-based at every hop: a key is forwarded (value may be `nil`) only when
  the caller supplied it, and all five are ABSENT for a non-resume run, whose
  opts stay byte-identical.
  """
  @spec resume_fact_keys() :: [atom()]
  def resume_fact_keys, do: @resume_fact_keys

  @doc """
  Admits a task's explicit model selection against a configuration snapshot.

  A present `:model_spec` takes precedence over legacy `:model_id`, including
  when the spec is invalid; it must never silently fall back to the legacy id.
  The schema owns validation and resolution. Explicit specs retain only the
  resolved provider-profile/model/effort identity, never caller-supplied extra
  fields, runtime profiles or credentials. Call before persisting/enqueuing the
  task, and again at execution time in case configuration changed since admission.

  Auto (no spec and nil/empty legacy id) omits both selection keys and the lock.
  A model spec forces `model_id_locked: true`; a legacy id only keeps an existing
  truthy lock (normalized to true), so model-selection scripts still apply to
  unlocked legacy tasks. Unrelated task opts are preserved.
  """
  @spec admit_model_selection(keyword(), map()) :: {:ok, keyword()} | {:error, term()}
  def admit_model_selection(opts, config) do
    selection =
      if Keyword.has_key?(opts, :model_spec),
        do: {:model_spec, Keyword.get(opts, :model_spec)},
        else: legacy_selection(Keyword.get(opts, :model_id))

    case selection do
      :auto ->
        {:ok, Keyword.drop(opts, [:model_spec, :model_id, :model_id_locked])}

      {:model_spec, value} when not is_map(value) ->
        {:error, :invalid_model_spec}

      {kind, value} ->
        case EvoGit.Config.Schema.resolve_model_spec(config, value) do
          {:ok, resolved} ->
            source =
              if kind == :model_spec,
                do: Keyword.put(opts, :model_spec, canonical_model_spec(resolved)),
                else: opts

            {:ok, put_model_selection(opts, source)}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp legacy_selection(value) when value in [nil, ""], do: :auto
  defp legacy_selection(value), do: {:explicit, value}

  ## Interactive sessions (`:session_mode`)

  # The closed set of session drivers: `"oneshot"` (today's one-shot agent —
  # finish on the first tool-free reply) and `"interactive"` (yield to
  # `:awaiting_input` and wait for the next user message).
  @session_modes ["oneshot", "interactive"]

  @doc """
  Normalizes an interactive-session mode VALUE to its canonical string form.

  `nil` (the opt is absent) means the default `"oneshot"`. The value is a
  STRING at the data plane — exactly like `:mode` — so an atom or any other
  value raises a descriptive `ArgumentError` rather than being coerced.
  """
  @spec session_mode(term()) :: String.t()
  def session_mode(nil), do: "oneshot"
  def session_mode(mode) when mode in @session_modes, do: mode

  def session_mode(other),
    do: raise(ArgumentError, "invalid session_mode: #{inspect(other)}")

  @doc """
  Admits the OPTIONAL `:session_mode` task opt before the task is enqueued and
  persisted — the non-raising counterpart of `session_mode/1`, because it runs
  inside the registry GenServer (a raise there would kill the registry).

  - absent → `{:ok, opts}` unchanged; `"oneshot"` applies at build time, so the
    opt is never required and no existing caller changes;
  - `"oneshot"` / `"interactive"` → `{:ok, opts}` with the canonical string;
  - anything else (including an atom) → `{:error, :invalid_session_mode}`.
  """
  @spec admit_session_mode(keyword()) :: {:ok, keyword()} | {:error, :invalid_session_mode}
  def admit_session_mode(opts) do
    case fetch_session_mode(opts) do
      :error -> {:ok, opts}
      {:ok, mode} when mode in @session_modes -> {:ok, put_session_mode(opts, mode)}
      {:ok, _other} -> {:error, :invalid_session_mode}
    end
  end

  # `:session_mode` is a STRING-keyed persisted opt (`EvoGit.Store.Codec`'s
  # `@string_opt_keys`), so the DECODED opts a resumed/re-dispatched task reads
  # carry `{"session_mode", value}` while a caller handing `start_task/2` raw
  # opts carries the atom key. `session_mode_opt/1` is the ONE reader; it
  # prefers the STRING spelling (the decoded data-plane default), then the atom
  # one, so an admitted task and a decoded row agree.
  @doc """
  Reads the OPTIONAL `:session_mode` task opt under EITHER key spelling,
  preferring the STRING spelling (the persisted/decoded form) and falling back
  to the atom spelling. Returns `nil` when absent. TOTAL.
  """
  @spec session_mode_opt(keyword() | term()) :: term() | nil
  def session_mode_opt(opts) when is_list(opts) do
    case List.keyfind(opts, "session_mode", 0) do
      {"session_mode", mode} -> mode
      nil -> Keyword.get(opts, :session_mode)
    end
  end

  def session_mode_opt(_opts), do: nil

  defp fetch_session_mode(opts) do
    case session_mode_opt(opts) do
      nil -> if session_mode_key?(opts), do: {:ok, nil}, else: :error
      mode -> {:ok, mode}
    end
  end

  # Presence of EITHER spelling, so an explicit `nil` value stays distinct from
  # an absent key (an explicit nil is an invalid mode; absent means "oneshot").
  defp session_mode_key?(opts) do
    List.keymember?(opts, "session_mode", 0) or Keyword.has_key?(opts, :session_mode)
  end

  # Rewrites the spelling that was actually present, so an admitted decoded row
  # never carries the same key twice.
  defp put_session_mode(opts, mode) do
    if List.keymember?(opts, "session_mode", 0),
      do: List.keyreplace(opts, "session_mode", 0, {"session_mode", mode}),
      else: Keyword.put(opts, :session_mode, mode)
  end

  ## Per-agent persistent state (`:persistent_state`)

  @doc """
  Normalizes the `:persistent_state` task-option VALUE to a boolean.

  `nil` (the opt is absent) means the default `true`: a task that does not opt
  out of persistence persists per-agent state for its root agent and every
  descendant. Only booleans are accepted — a string, atom or number raises a
  descriptive `ArgumentError` rather than being coerced.
  """
  @spec persistent_state(term()) :: boolean()
  def persistent_state(nil), do: true
  def persistent_state(value) when is_boolean(value), do: value

  def persistent_state(other),
    do: raise(ArgumentError, "invalid persistent_state: #{inspect(other)}")

  @doc """
  Admits the OPTIONAL `:persistent_state` task opt before the task is enqueued
  and persisted — the non-raising counterpart of `persistent_state/1`, because
  it runs inside the registry GenServer (a raise there would kill the registry).

  - a WORKSPACE RUN (`:workspace`, set by `admit_task_path/1` when the task runs
    on a workspace point) → `{:ok, opts}` with `persistent_state: false`,
    whatever was asked for: a workspace run owns one worktree PER member and no
    single restorable run of its own, so it must never claim restorability
    (`EvoGit.TaskRegistry.Pause` refuses pausing it for the same reason);
  - absent → `{:ok, opts}` unchanged; the default `true` applies at build time,
    so the opt is never required and no existing caller changes;
  - `nil` → `{:ok, opts}` unchanged (`nil` means "unset", i.e. the default);
  - `true` / `false` → `{:ok, opts}` with the boolean;
  - anything else (a string, atom, number, …) →
    `{:error, :invalid_persistent_state}`.
  """
  @spec admit_persistent_state(keyword()) ::
          {:ok, keyword()} | {:error, :invalid_persistent_state}
  def admit_persistent_state(opts) do
    if workspace_run?(opts) do
      {:ok, Keyword.put(opts, :persistent_state, false)}
    else
      case Keyword.fetch(opts, :persistent_state) do
        :error -> {:ok, opts}
        {:ok, nil} -> {:ok, opts}
        {:ok, value} when is_boolean(value) -> {:ok, Keyword.put(opts, :persistent_state, value)}
        {:ok, _other} -> {:error, :invalid_persistent_state}
      end
    end
  end

  ## Task path (`:path`)

  @doc """
  Admits a task's `:path`, RESOLVING a Virtual Context Tree point into the OS
  path the task runs in (`docs/vct-links.md` §3, §6, `docs/workspace-model.md`
  §3).

  A `vct:///…` point is a location name: a WORKSPACE point is a WORKSPACE RUN
  (the root agent sits one directory ABOVE every member repository, which are
  all writable), while a project or reserved link point executes in the OS path
  it binds. Admission keeps the data-plane contract — `:path` is an OS path
  before enqueue — by REWRITING it, and records where it came from so the
  runtime knows the task's location (`:vct_point`, plus the workspace facts
  `:workspace` / `:workspace_point` for a workspace run).

  Non-raising by contract — it runs inside the registry GenServer, where a raise
  would kill the registry (`build_common_runtime_opts/3` is the raising
  counterpart for direct callers).

  - absent, or `nil` → `{:ok, opts}` unchanged (the repo-less `:reflect` task has
    no path, and that must stay valid);
  - a binary starting with `"vct:"` → resolved through
    `EvoGit.VCT.executable_location/1` (the ONE shared point resolution):
    - a WORKSPACE point of a GENESIS task (`task_type == :genesis`, or an
      explicit `:mode` of `"genesis"` / `:genesis`) → `{:ok, opts}` with
      `:path` rewritten to the workspace's PRIMARY member repository and every
      workspace marker dropped: a genesis task is an ordinary single-repository
      run in that member (`EvoGit.TaskRegistry.TaskExecutor.genesis_repo_opts!/1`
      still rewrites it at execution), so it stays persistent/pausable and its
      PERSISTED row carries no `:workspace` / `:workspace_point` / `:vct_point`;
    - any other task on a WORKSPACE point → `{:ok, opts}` with `:path`
      rewritten to the workspace's physical directory, `:vct_point` and
      `:workspace_point` set to the canonical point, `:workspace` set to the
      STRING-keyed workspace map (`EvoGit.Core.Workspace.to_map/1`, read through
      `EvoGit.VCT.workspace_entries/2` with `workspace_for_path/1` as the
      fallback) and `:persistent_state` FORCED to `false` (a workspace run is
      non-persistent and non-pausable — there is no restorable one-repo run);
    - any other point (project, reserved system link) → `{:ok, opts}` with
      `:path` rewritten to the link's OS target and `:vct_point` set (NO
      workspace keys: it is an ordinary repository task);
    - an unresolvable point (no row, unparseable `"vct:garbage"`, a dead VCT
      server) → `{:error, :vct_link_unresolvable}` — a point that names nothing
      has nowhere to execute, and a workspace whose every member is unresolved
      is refused the SAME way;
  - any other present, non-binary value (atom, number, map, …) →
    `{:error, :invalid_path}`;
  - every ordinary binary → `{:ok, opts}` UNCHANGED (its `:vct_point` /
    workspace keys, if a resumed row carries them, are preserved).
    Absoluteness and existence are deliberately NOT validated here: this gate
    only resolves VCT points, so no existing caller's path handling changes.

  `task_type` is the OPTIONAL second argument: only `:genesis` changes the
  verdict (a genesis task on a workspace point is a single-repository run in the
  PRIMARY member, see above). An explicit `:mode` of `"genesis"` / `:genesis`
  is accepted for the same detection; any other mode — including garbage that
  the raising `mode_atom/2` would reject — is simply "not genesis", never a
  crash. `admit_task_path/1` (no task type) therefore keeps today's behaviour
  for every caller that does not know the task type, such as resume
  re-admission of an already-admitted OS path.
  """
  @spec admit_task_path(keyword(), term()) ::
          {:ok, keyword()} | {:error, :vct_link_unresolvable | :invalid_path}
  def admit_task_path(opts, task_type \\ nil) do
    case Keyword.fetch(opts, :path) do
      :error ->
        {:ok, opts}

      {:ok, nil} ->
        {:ok, opts}

      {:ok, path} when is_binary(path) ->
        if vct_point?(path), do: admit_vct_point(opts, path, task_type), else: {:ok, opts}

      {:ok, _other} ->
        {:error, :invalid_path}
    end
  end

  # ONE spelling of "this binary is a VCT point": the canonical `vct:` scheme
  # prefix. Deliberately prefix-based, not parse-based, so an unparseable
  # `"vct:garbage"` is still routed through the resolver (and refused) rather
  # than treated as an OS path.
  defp vct_point?(path), do: String.starts_with?(path, "vct:")

  # Admission of a `vct:` point: the point must RESOLVE (a row exists) and
  # resolve to a location the task can run in. Both halves answer the SAME
  # refusal, because a point that cannot name an executable location is one
  # fact from the caller's point of view. The resolution itself lives in
  # `EvoGit.VCT.executable_location/1`, shared with interactive-session start.
  defp admit_vct_point(opts, point, task_type) do
    cond do
      EvoGit.Core.Workspace.point?(point) and genesis_task?(opts, task_type) ->
        admit_genesis_workspace_point(opts, point)

      EvoGit.Core.Workspace.point?(point) ->
        admit_workspace_point(opts, point)

      true ->
        admit_link_point(opts, point)
    end
  end

  # `true` for a GENESIS task: the task type `start_task/2` already knows, or an
  # explicit `"genesis"` mode opt (atom included). Read DEFENSIVELY — admission
  # must never crash on a garbage `:mode` (the raising `mode_atom/2` is the
  # executor's, not this gate's), so anything else is simply "not genesis".
  defp genesis_task?(opts, task_type) do
    task_type == :genesis or point_opt(opts, :mode) in ["genesis", :genesis]
  end

  # A GENESIS task on a WORKSPACE point is NOT a workspace run: it executes in
  # the workspace's PRIMARY member repository as an ordinary single-repository
  # task (`EvoGit.TaskRegistry.TaskExecutor.genesis_repo_opts!/1` rewrites the
  # run the same way at execution time). Admitting it here means the ENQUEUED,
  # SPAWNED and PERSISTED opts already carry that member's OS `:path` and no
  # workspace marker — so the row stays persistent/pausable like any other repo
  # task instead of being classified as a non-pausable workspace run.
  defp admit_genesis_workspace_point(opts, point) do
    case workspace_entry(point) do
      {:ok, entry} ->
        case entry |> EvoGit.Core.Workspace.from_entry() |> EvoGit.Core.Workspace.primary() do
          %EvoGit.Core.Workspace.Member{path: path} when is_binary(path) and path != "" ->
            {:ok, opts |> Keyword.put(:path, path) |> drop_workspace_run_keys()}

          # A PRIMARY member with no usable path has nowhere to execute: the same
          # refusal an unresolvable point answers.
          _no_usable_primary ->
            {:error, :vct_link_unresolvable}
        end

      {:error, _reason} ->
        {:error, :vct_link_unresolvable}
    end
  end

  # The workspace markers a genesis admission drops (both spellings, because a
  # caller may hand back a partially decoded row): the task must look like —
  # and pause — an ordinary repository run.
  @genesis_dropped_keys [:workspace, :workspace_point, :vct_point, :workspace_bases]

  defp drop_workspace_run_keys(opts) do
    Enum.reduce(@genesis_dropped_keys, opts, fn key, acc ->
      acc |> List.keydelete(key, 0) |> List.keydelete(Atom.to_string(key), 0)
    end)
  end

  # A project / reserved system point: an ordinary repository task in the OS
  # path the link binds, carrying the canonical point.
  defp admit_link_point(opts, point) do
    case EvoGit.VCT.executable_location(point) do
      {:ok, %{point: canonical_point, path: os_path}} ->
        {:ok,
         opts
         |> Keyword.put(:path, os_path)
         |> Keyword.put(:vct_point, canonical_point)}

      {:error, :vct_link_unresolvable} ->
        {:error, :vct_link_unresolvable}
    end
  end

  # A WORKSPACE point: a workspace RUN. The workspace's members are all
  # writable and the root agent works ONE level above them, so the run's path is
  # the workspace's own (materialized) directory and the workspace facts ride the
  # opts for the runtime. Non-persistent by construction: there is no single
  # restorable repo run, so `:persistent_state` is FORCED `false` here whatever
  # the caller asked for.
  defp admit_workspace_point(opts, point) do
    case workspace_entry(point) do
      {:ok, entry} ->
        workspace = EvoGit.Core.Workspace.from_entry(entry)

        case {workspace.members, workspace_run_path(workspace, point)} do
          {[_member | _rest], path} when is_binary(path) ->
            {:ok,
             opts
             |> Keyword.put(:path, path)
             |> Keyword.put(:vct_point, workspace.point)
             |> Keyword.put(:workspace, EvoGit.Core.Workspace.to_map(workspace))
             |> Keyword.put(:workspace_point, workspace.point)
             |> Keyword.put(:persistent_state, false)}

          # A workspace with no RESOLVED member has nothing to execute in, and a
          # point that names no directory has nowhere to execute: both are the
          # ONE refusal the caller can act on.
          _unresolvable ->
            {:error, :vct_link_unresolvable}
        end

      {:error, _reason} ->
        {:error, :vct_link_unresolvable}
    end
  end

  # The workspace facts, read from the ONE batched workspace read. A point that
  # the single-workspace form does not know is retried through
  # `workspace_for_path/1` (the "which workspace owns this point/path" read), so
  # a caller-supplied spelling that only the ownership index knows still
  # admits. Anything else propagates its own refusal.
  defp workspace_entry(point) do
    case EvoGit.VCT.workspace_entries(point, []) do
      {:ok, entry} when is_map(entry) and map_size(entry) > 0 -> {:ok, entry}
      {:error, :not_found} -> EvoGit.VCT.workspace_for_path(point)
      {:error, reason} -> {:error, reason}
      _not_found -> {:error, :not_found}
    end
  end

  # The directory the workspace run executes in — the ONE derivation the whole
  # system shares (`EvoGit.AgentScheduler.WorkspaceDispatch.repo_root/2`): the
  # workspace's own resolved `path` wins, and the location resolver's physical
  # path (which reconciles the VCT tree as a side effect) is the fallback.
  defp workspace_run_path(%EvoGit.Core.Workspace{} = workspace, point) do
    os_path =
      case EvoGit.VCT.executable_location(point) do
        {:ok, %{path: path}} -> blank_to_nil(path)
        {:error, :vct_link_unresolvable} -> nil
      end

    EvoGit.AgentScheduler.WorkspaceDispatch.repo_root(workspace, %{context_node: %{repo: os_path}})
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  # The RAISING counterpart of the point resolution inside `admit_task_path/1`,
  # for direct builders that bypass the registry admission gate. Returns the OS
  # path to run in plus the canonical point (or `nil`), and turns an unresolvable
  # point into a descriptive `ArgumentError` (a spec error) rather than a silent
  # run in a nonexistent location. A non-point path is returned untouched, so
  # every existing caller stays byte-identical.
  defp executable_location!(path) when is_binary(path) do
    if vct_point?(path) do
      case EvoGit.VCT.executable_location(path) do
        {:ok, %{point: canonical_point, path: os_path}} ->
          {os_path, canonical_point}

        {:error, :vct_link_unresolvable} ->
          raise ArgumentError,
                "invalid task path #{inspect(path)}: the VCT point does not resolve to an " <>
                  "executable OS path (no link row names it, or the VCT is unavailable)"
      end
    else
      {path, nil}
    end
  end

  defp executable_location!(path), do: {path, nil}

  @doc """
  Builds common runtime options for genesis and evolve tasks.

  Model selections must already have passed `admit_model_selection/2` at task
  admission/execution; this builder preserves the existing tuple-return API.

  Returns `{nil, runtime_opts}` — the first element is `nil` (the input arg,
  unused for genesis/evolve; resume-from tasks prepend context to the objective
  separately). `:persistent_state` is ALWAYS present as a boolean (`true` when
  the task did not opt out, and `false` for a workspace run); every other
  optional key is omitted when unset.

  A task whose `:path` is still a `vct:` point (a direct caller that bypassed
  `admit_task_path/1`) is resolved here — through
  `EvoGit.VCT.executable_location/1` — and `:repo_path` becomes the OS path it
  names, while an unresolvable point raises a descriptive `ArgumentError`. The
  location facts (`:vct_point`, and `:workspace` / `:workspace_point` for a
  workspace run) are carried on for an ADMITTED point, from the point itself
  when it was just resolved and from the task opts otherwise. A CONTINUED
  workspace task additionally carries `:workspace_bases` — its per-member
  starting commits, a runtime-only STRING-keyed `%{member_id => commit_sha}`
  map forwarded from the input opts only when it is a non-empty map (never
  persisted, so it never round-trips through the task row). An ordinary task's
  runtime opts are UNCHANGED: the workspace keys are simply absent for it.

  The PAIR is load-bearing: EVERY caller discards element 0, but ~20 tests
  pattern-match the tuple, so the arity and shape must not change. Element 0 is
  a reserved placeholder no caller may consume; dropping it (returning the
  keyword list alone) would be a test-visible break, not a cleanup.
  """
  @spec build_common_runtime_opts(keyword(), String.t(), atom() | String.t()) ::
          {nil, keyword()}
  def build_common_runtime_opts(opts, task_id, task_type) do
    # Defense in depth: `admit_task_path/1` is the NON-raising registry gate that
    # RESOLVES a VCT point before a task is enqueued; a direct caller of this
    # builder never saw that gate, so it resolves the point here and raises
    # instead of silently running a task in a location that names nothing.
    {repo_path, derived_point} = executable_location!(Keyword.fetch!(opts, :path))

    # The location facts of an admitted point: the point just resolved wins
    # (it is the authoritative spelling), otherwise the task opts carry them from
    # admission. `:vct_point` / `:workspace` / `:workspace_point` ARE in
    # `EvoGit.Store.Codec`'s atomized set, so a decoded row hands them back
    # atom-keyed like a caller's opts; the readers below still accept both
    # spellings defensively, which is harmless (an atom key wins, the string
    # fallback never fires).
    vct_point = derived_point || point_opt(opts, :vct_point)

    # The workspace facts of a WORKSPACE RUN (`docs/workspace-model.md` §3): the
    # STRING-keyed workspace map plus its canonical point. Both are ABSENT for
    # every ordinary task, whose runtime opts stay byte-identical.
    workspace = EvoGit.Core.Workspace.from_opts(point_opt(opts, :workspace))
    workspace_point = workspace_point(workspace, point_opt(opts, :workspace_point))

    # The per-member starting commits of a CONTINUED workspace task
    # (`merge_from` / `resume_from` decide them; `docs/workspace-model.md` §3):
    # a runtime-only STRING-keyed `%{member_id => commit_sha}` map, forwarded
    # only when non-empty. It is never persisted — nothing puts it on the task
    # opts for the store — and is ABSENT for every ordinary run, whose runtime
    # opts stay byte-identical.
    workspace_bases = Keyword.get(opts, :workspace_bases)

    mode = Keyword.get(opts, :mode, "simple")

    Application.ensure_all_started(:evo_git)

    # Per-agent persistent state (boolean, DEFAULT true). Unlike `:session_mode`
    # below, this key is NEVER omitted: a task that does not opt out persists
    # per-agent state, and the runtime reads an explicit boolean. Strictness is
    # the same convention as `:mode` / `:session_mode` (an invalid data-plane
    # value raises), while `admit_persistent_state/1` is the non-raising gate
    # the registry calls before enqueue. A workspace run is FORCED `false`: there
    # is no single restorable repo run behind it.
    persistent_state =
      if workspace, do: false, else: persistent_state(Keyword.get(opts, :persistent_state))

    runtime_opts = [
      repo_path: repo_path,
      mode: mode_atom(task_type, mode),
      task_id: task_id,
      persistent_state: persistent_state
    ]

    # Interactive-session driver selection. Same strictness convention as
    # `:mode` above: the data-plane value is a STRING, an atom (or any other
    # value) raises. Read under BOTH spellings (`session_mode_opt/1`) so a
    # DECODED row (string key) and an admitted task (atom key) agree; omitted
    # when it is the default so every one-shot runtime path is unchanged.
    session_mode = session_mode(session_mode_opt(opts))

    node_path = Keyword.get(opts, :node_path)

    # A WORKSPACE RUN bases every member on its own seeded/HEAD commit
    # (`Runtime.Workspace.member_bases/2`), so a single caller-supplied
    # path-less `:starting_commit` is meaningless there: dropping it keeps a
    # workspace run's runtime opts free of the repo-scoped key, while an
    # ordinary repo run still threads it byte-identically.
    starting_commit = if workspace, do: nil, else: Keyword.get(opts, :starting_commit)

    archive = Keyword.get(opts, :archive)

    # Custom agent selection: thread the agents.toml agent id through to the
    # runtime so genesis/evolve spawn the custom agent as the root agent.
    agent = Keyword.get(opts, :agent)

    # Per-task build system selection: threads the selected build system atom
    # into the runtime opts for genesis tasks.
    build_system = Keyword.get(opts, :build_system)

    # Multi-modal data input (images/audio) for the initial objective —
    # see EvoGit.Attachments. Validated here (spec-error style: malformed
    # payloads fail the task start with a descriptive ArgumentError, exactly
    # like the mode validation above). Deliberately NO model-capability
    # checking. The key is omitted when nil/[] (mirrors the :model_id
    # omit-when-absent pattern).
    attachments = Keyword.get(opts, :attachments)
    EvoGit.Attachments.validate(attachments)

    # Per-task quality level (SPEED ↔ QUALITY trade-off): normalised leniently
    # here (unknown value → warn + "balanced"). The key is omitted for the
    # default so every downstream path is unchanged when unset.
    quality_level = EvoGit.QualityLevel.normalize(Keyword.get(opts, :quality_level))

    # Task-level PAUSE resume narration selector (`:clean_pause | :dirty_pause`).
    # `EvoGit.TaskRegistry.Pause.resume/4` puts it on the SPAWN opts only (the
    # persisted task opts are never mutated), and only for a resumed run: the key
    # is OMITTED whenever it is absent or not one of the two known kinds, so a
    # normal run's runtime opts stay byte-identical. `EvoGit.Runtime.Helpers`
    # forwards it into the agent spec, which turns it into the dispatch ctx
    # `resume_kind` (`:restore_agent_state` + the resume narration/repair).
    resume_kind = Keyword.get(opts, :resume_kind)

    # The resumed ROOT run's durable facts, pre-resolved by
    # `EvoGit.TaskRegistry.Pause.resume/4`: `:pause_commit`, `:resume_agent_id`,
    # `:resume_current_commit`, `:resume_branch` and `:resume_anchor_ref`. A
    # pause resume ALWAYS carries every key (nil included: "resolved, nothing
    # stored"), so presence — not a non-nil value — is what tells
    # `EvoGit.AgentScheduler.Dispatch` that the scheduler must not read the
    # durable store itself. Absent for every other run, whose runtime opts stay
    # byte-identical.
    runtime_opts =
      runtime_opts
      |> put_if(:node_path, node_path)
      |> put_if(:starting_commit, starting_commit)
      |> put_if(:archive, archive)
      |> put_model_selection(opts)
      |> put_if(:agent, agent, fn value -> is_binary(value) and value != "" end)
      |> put_if(:build_system, build_system)
      |> put_if(:attachments, attachments, fn value -> value not in [nil, []] end)
      |> put_if(:quality_level, quality_level, fn value -> value != "balanced" end)
      |> put_if(:session_mode, session_mode, fn value -> value != "oneshot" end)
      |> put_if(:vct_point, vct_point, fn value -> is_binary(value) and value != "" end)
      |> put_if(:workspace, workspace_to_map(workspace), fn value -> is_map(value) end)
      |> put_if(:workspace_point, workspace_point, fn value ->
        is_binary(value) and value != ""
      end)
      |> put_if(:workspace_bases, workspace_bases, fn value ->
        is_map(value) and map_size(value) > 0
      end)
      |> put_if(:resume_kind, resume_kind, fn value ->
        value in [:clean_pause, :dirty_pause]
      end)
      |> put_resume_facts(opts)

    {nil, runtime_opts}
  end

  # Reads a task opt under EITHER spelling: `:vct_point` / `:workspace` /
  # `:workspace_point` are set by `admit_task_path/1` with atom keys AND
  # `EvoGit.Store.Codec` atomizes them, so a DECODED persisted row hands them
  # back atom-keyed too; the string fallback is kept defensively (it never fires
  # for a decoded row) so a resumed or continued task finds them under either
  # shape.
  defp point_opt(opts, key) when is_list(opts) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        value

      :error ->
        case List.keyfind(opts, Atom.to_string(key), 0) do
          {_key, value} -> value
          nil -> nil
        end
    end
  end

  defp point_opt(_opts, _key), do: nil

  # `true` when the opts carry the workspace facts `admit_task_path/1` sets for a
  # workspace run. The verdict is the ONE predicate
  # `EvoGit.Core.Workspace.run?/1` — keyed on the `:workspace` opt (either
  # spelling) — so `:workspace => false`, `nil` and a pointless map are all "not
  # a run".
  defp workspace_run?(opts), do: EvoGit.TaskRegistry.WorkspaceFacts.workspace_run?(opts)

  # The canonical point of an ADMITTED workspace run: the explicit
  # `:workspace_point` opt when present, else the point the `:workspace` map
  # itself carries (a caller that supplied only the map still yields a usable
  # pair). `nil` for every ordinary task.
  defp workspace_point(nil, _explicit), do: nil

  defp workspace_point(%EvoGit.Core.Workspace{point: point}, explicit) do
    cond do
      is_binary(explicit) and explicit != "" -> explicit
      is_binary(point) and point != "" -> point
      true -> nil
    end
  end

  # The STRING-keyed map carried on the runtime opts (`nil` for an ordinary
  # task, omitted by the `put_if` predicate).
  defp workspace_to_map(nil), do: nil

  defp workspace_to_map(%EvoGit.Core.Workspace{} = workspace),
    do: EvoGit.Core.Workspace.to_map(workspace)

  # Forwards the resume facts (see `resume_fact_keys/0`) PRESENCE-based: a key
  # present on the task opts is put with its value (`nil` included), an absent
  # key stays absent so a non-resume run's runtime opts are byte-identical.
  defp put_resume_facts(runtime_opts, opts) do
    Enum.reduce(@resume_fact_keys, runtime_opts, fn key, acc ->
      if Keyword.has_key?(opts, key),
        do: Keyword.put(acc, key, Keyword.get(opts, key)),
        else: acc
    end)
  end

  # resolved.model_spec is a ReqLLM identifier, not the task's selection map.
  # Project only non-secret identity fields, including resolved defaults.
  defp canonical_model_spec(resolved) do
    spec = %{
      "provider_profile_id" => resolved.provider_profile_id,
      "model" => resolved.model
    }

    if is_nil(resolved.reasoning_effort),
      do: spec,
      else: Map.put(spec, "reasoning_effort", resolved.reasoning_effort)
  end

  # Admission canonicalizes specs and removes Auto locks; direct builders retain
  # the supplied selection and legacy truthy locks without resolving again.
  defp put_model_selection(target, source) do
    target = Keyword.drop(target, [:model_spec, :model_id, :model_id_locked])

    cond do
      Keyword.has_key?(source, :model_spec) ->
        target
        |> Keyword.put(:model_spec, Keyword.fetch!(source, :model_spec))
        |> Keyword.put(:model_id_locked, true)

      legacy_selection(Keyword.get(source, :model_id)) != :auto ->
        target
        |> Keyword.put(:model_id, Keyword.fetch!(source, :model_id))
        |> put_if_true(:model_id_locked, Keyword.get(source, :model_id_locked))

      true ->
        put_if_true(target, :model_id_locked, Keyword.get(source, :model_id_locked))
    end
  end

  # Puts `key => value` when `predicate.(value)` is truthy; the default
  # predicate is plain truthiness of the value, mirroring the original
  # `if value, do: Keyword.put(...)` conditionals.
  defp put_if(keywords, key, value, predicate \\ & &1) do
    if predicate.(value), do: Keyword.put(keywords, key, value), else: keywords
  end

  # Puts `key => true` (never the value itself) when `value` is truthy —
  # mirrors the model_id_locked pass-through, which only records that the
  # lock is on.
  defp put_if_true(keywords, key, value) do
    if value, do: Keyword.put(keywords, key, true), else: keywords
  end

  @doc """
  Converts an evolution mode string to its atom form.
  """
  def evolution_mode_atom("simple"), do: :simple
  def evolution_mode_atom("custom"), do: :custom

  def evolution_mode_atom(other),
    do: raise(ArgumentError, "invalid evolution mode: #{inspect(other)}")

  @doc """
  Converts a genesis mode string to its atom form.
  """
  def genesis_mode_atom("new"), do: :new
  def genesis_mode_atom("existing"), do: :existing

  def genesis_mode_atom("custom"),
    do:
      raise(ArgumentError, "custom mode is evolve-only; use an evolve task with mode \"custom\"")

  def genesis_mode_atom(other),
    do: raise(ArgumentError, "invalid genesis mode: #{inspect(other)}")

  @doc """
  Dispatches to the correct mode resolver based on the task type, with
  separate `genesis_mode_atom/1` (new/existing) and `evolution_mode_atom/1`
  (simple/custom) functions. Note: genesis tasks with mode "custom" raise a
  specific evolve-only error instead of the generic invalid-mode error.
  """
  def mode_atom(:genesis, mode), do: genesis_mode_atom(mode)
  def mode_atom(:evolve, mode), do: evolution_mode_atom(mode)
end
