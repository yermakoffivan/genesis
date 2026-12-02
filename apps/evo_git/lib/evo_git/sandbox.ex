defmodule EvoGit.Sandbox do
  @moduledoc """
  Multi-platform sandbox dispatch module.

  Dispatches sandboxed command execution to the appropriate platform backend:

    * **Linux (systemd)** — `systemd-run` with full sandboxing: filesystem isolation,
      resource limits (CPU, memory), syscall filtering, and process isolation.
    * **Linux (bwrap)** — bubblewrap sandboxing (filesystem isolation, no resource limits).
    * **macOS** — `sandbox-exec` with filesystem isolation (read/write restrictions).
    * **Windows** — No sandbox; commands run directly.

  The active backend is determined by `EvoGit.Platform.sandbox_backend/0` unless
  overridden via the `[sandbox] backend` config key (`:auto` (default) → platform
  detection, `:systemd` → systemd-run, `:bwrap` → bubblewrap; explicit choices are
  availability-gated with fallback to no sandbox).

  The NO-SANDBOX state is reported honestly instead of silently: `backend_reason/0`
  returns a human-readable explanation of the current isolation state (including
  `EvoGit.Sandbox.None`, where commands run with no OS-level isolation at all), and
  `warn_if_unisolated/0` — called from every dispatch entry point (`run/4`,
  `run_with_partial/5,6,7`, `spawn_detached/1`) — logs a ONE-TIME warning when the
  configuration DEMANDS isolation (`[sandbox] mode = "enabled"`, or an explicit
  `[sandbox] backend`) while no backend is usable.

  ## Writable member worktrees (VCT workspace run)

  A process that carries `Process.get(:workspace_members)` — the
  `%{id, path, worktree}` maps installed by the workspace runner, one per member
  repository — runs a multi-repo WORKSPACE task. That list is the ONE canonical
  sandbox-fact carrier: the session/worker process installs it in
  `EvoGit.Agent.Session.WorkspaceInstall`, and `EvoGit.ToolRuntime.Executor`
  re-installs the identical shape inside every spawned tool task, so no dispatch
  path (a foreground shell, a `run_with_partial/7` background read, a skill
  script) can silently lose the grant. Its cwd is `workspaces/<slug>` INSIDE the
  agent's own git worktree of the VCT root repository
  (`<vct root>/.genesis/workers/worker_T<n>_A<m>`): a real directory holding one
  directory symlink per member id plus the workspace's own `CONTEXT.md` (a
  regular file tracked by the VCT repository). The member repositories are
  reached through those symlinks, so each member contributes its own real
  worktree the agent is expected to modify.

  The dispatcher therefore hands the backend a POSITIVE structural grant instead
  of a narrowing:

    * `write_roots: [member worktree …, workspace directory]` — one entry per
      member worktree, in member order, followed by the workspace directory
      itself, deduplicated. The VCT ROOT repository is NEVER a write root: the
      rest of the VCT tree stays read-only (so no other task's worktree and no
      framework working tree is writable), and no real repository working tree
      is either.
    * `git_metadata_dir: [member git metadata dir …, vct root git metadata dir]`
      — derived per member worktree by the SAME
      `EvoGit.Sandbox.Helpers.git_metadata_dir/2` the spec uses, so a linked
      worktree (`.git` is a `gitdir:` FILE) yields the repository's COMMON dir
      (objects/refs/config are shareable there), plus the VCT ROOT repository's
      own metadata dir (`<vct root>/.git`, which also holds
      `.git/worktrees/<name>`): the workspace's `CONTEXT.md` commit runs `git`
      from the workspace directory inside that worktree, so the VCT repository's
      metadata must stay writable while the rest of the VCT tree is denied.
    * `workspace_write_paths: [workspace directory]` — this run's own
      `CONTEXT.md` anchor (always present on a grant, `[]` when unknown). macOS
      renders exactly this list as its genesis-scoped write grant for a
      workspace spec INSTEAD of the config/data dirs, so a shell can reach this
      run's CONTEXT.md anchor and no other task's data.

  A caller-supplied `:write_roots` is REPLACED by the grant (the grant is what
  the workspace run means), `read_only_cwd` is NOT forced, and every other key
  (observability such as `:execution_id`) is preserved: the grant is exactly
  every member's worktree plus the workspace directory as write roots, with
  every member's git metadata dir and the VCT repository's as a LIST. On
  `EvoGit.Sandbox.None` the same one-time notice names the workspace case: the
  member worktrees and the workspace worktree directory are writable by the
  TOOLS but protected only by them.
  """

  require Logger

  alias EvoGit.Platform

  # One-time (per BEAM) latch for the "demands isolation, but runs unisolated"
  # warning. `:persistent_term` is the documented once-only home here (the app
  # has no boot hook that could evaluate the sandbox state up front).
  @unisolated_warning_key {__MODULE__, :unisolated_warning_emitted}

  @type capabilities :: %{
          filesystem_isolation: boolean(),
          resource_limits: boolean(),
          backend: :systemd_run | :bwrap | :sandbox_exec | :none
        }

  @doc """
  Returns the active sandbox backend module based on config and platform availability.

  A test may pin the module through the call-time seam
  `Application.get_env(:evo_git, :sandbox_backend_override)` (unset → the normal
  config/platform resolution, so production behavior is byte-identical).
  """
  @spec backend() :: module()
  def backend do
    case Application.get_env(:evo_git, :sandbox_backend_override) do
      module when is_atom(module) and module not in [nil, true, false] -> module
      _ -> configured_backend()
    end
  end

  defp configured_backend do
    case EvoGit.Config.resolve([:sandbox, :backend]) do
      :auto ->
        platform_backend()

      :systemd ->
        if Platform.systemd_available?(), do: EvoGit.Sandbox.Linux, else: EvoGit.Sandbox.None

      :bwrap ->
        if Platform.bwrap_available?(), do: EvoGit.Sandbox.Bwrap, else: EvoGit.Sandbox.None

      # nil (key not yet in the config schema) or any unknown value → platform detection
      _ ->
        platform_backend()
    end
  end

  @doc "Returns the capabilities of the active sandbox backend."
  @spec capabilities() :: capabilities()
  def capabilities do
    case backend() do
      EvoGit.Sandbox.Linux ->
        %{filesystem_isolation: true, resource_limits: true, backend: :systemd_run}

      EvoGit.Sandbox.Bwrap ->
        %{filesystem_isolation: true, resource_limits: false, backend: :bwrap}

      EvoGit.Sandbox.MacOS ->
        %{filesystem_isolation: true, resource_limits: false, backend: :sandbox_exec}

      EvoGit.Sandbox.None ->
        %{filesystem_isolation: false, resource_limits: false, backend: :none}
    end
  end

  @doc "Returns whether sandbox is currently enabled (considering mode + platform)."
  @spec enabled?() :: boolean()
  def enabled? do
    backend().enabled?()
  end

  @doc """
  Returns a short, human-readable description of the CURRENT isolation state.

  Unlike the bare boolean `enabled?/0`, this string is meant for operators, logs
  and the dashboard — it names the backend that actually isolates commands, and
  says plainly when nothing does:

    * `"systemd-run sandbox active (filesystem isolation + resource limits)"`
    * `"bwrap sandbox active (filesystem isolation, no resource limits)"`
    * `"sandbox-exec sandbox active (filesystem isolation)"`
    * for `EvoGit.Sandbox.None` (the honest Windows story) a `[sandbox] mode`-aware
      "no OS-level isolation" explanation naming the platform and the actionable
      `[sandbox] backend` / `[sandbox] mode` fix

  Derived from the resolved `[:sandbox, :mode]` / `[:sandbox, :backend]` and
  `backend().enabled?()` — never from `:os.type/0` alone.
  """
  @spec backend_reason() :: String.t()
  def backend_reason do
    backend = backend()

    if backend.enabled?() do
      active_reason(backend)
    else
      unisolated_reason(resolved_mode(), backend_setting())
    end
  end

  @doc """
  Logs a ONE-TIME warning when the configuration DEMANDS OS-level isolation but
  no backend is usable, so commands run unisolated.

  Called from every dispatch entry point (`run/4`, `run_with_partial/5,6,7`,
  `spawn_detached/1`). Exactly one warning is emitted per BEAM (latched in
  `:persistent_term`), it is actionable (`[sandbox] backend` / `[sandbox] mode`),
  and it is NEVER emitted when sandboxing is genuinely on or when it was
  deliberately turned off (`[sandbox] mode = "disabled"`).

  Total: a diagnostic must never break the command it describes — it always
  returns `:ok`.
  """
  @spec warn_if_unisolated() :: :ok
  def warn_if_unisolated do
    if :persistent_term.get(@unisolated_warning_key, false) do
      # Already warned in this BEAM — the fast path costs one read and never
      # re-resolves the backend.
      :ok
    else
      case warning_for(resolved_mode(), backend_setting(), backend().enabled?()) do
        nil ->
          :ok

        message ->
          :persistent_term.put(@unisolated_warning_key, true)
          Logger.warning(message)
          :ok
      end
    end
  end

  @doc false
  # The pure decision mapping behind `warn_if_unisolated/0`, exposed for tests.
  #
  # `nil` (no warning) when sandboxing is deliberately disabled, when a backend
  # genuinely isolates, or when `[sandbox] mode = "auto"` / `[sandbox] backend =
  # "auto"` simply fell back to no sandbox (the documented platform behavior).
  # A warning string when the configuration DEMANDS isolation — `mode =
  # "enabled"`, or an explicit `[sandbox] backend` — and none is in effect.
  @spec warning_for(atom(), atom(), boolean()) :: String.t() | nil
  def warning_for(:disabled, _backend_setting, _backend_enabled?), do: nil
  def warning_for(_mode, _backend_setting, true), do: nil
  def warning_for(:auto, :auto, false), do: nil

  def warning_for(mode, backend_setting, false) do
    "Sandbox: " <> unisolated_reason(mode, backend_setting)
  end

  @doc false
  # Clears the once-only warning latch; tests only (a latched warning must not
  # leak across test cases).
  @spec reset_unisolated_warning() :: :ok
  def reset_unisolated_warning do
    case :persistent_term.get(@unisolated_warning_key, nil) do
      nil -> :ok
      _ -> :persistent_term.erase(@unisolated_warning_key)
    end
  end

  defp active_reason(EvoGit.Sandbox.Linux),
    do: "systemd-run sandbox active (filesystem isolation + resource limits)"

  defp active_reason(EvoGit.Sandbox.Bwrap),
    do: "bwrap sandbox active (filesystem isolation, no resource limits)"

  defp active_reason(EvoGit.Sandbox.MacOS),
    do: "sandbox-exec sandbox active (filesystem isolation)"

  defp active_reason(module), do: "#{inspect(module)} sandbox active"

  # The resolved `[sandbox] mode`. The call-time seam
  # `Application.get_env(:evo_git, :sandbox_mode_override)` lets a test inject a
  # mode without mutating app-global config; unset → production resolution.
  defp resolved_mode do
    case Application.get_env(:evo_git, :sandbox_mode_override) do
      mode when mode in [:auto, :enabled, :disabled] -> mode
      _ -> EvoGit.Config.resolve([:sandbox, :mode]) || :auto
    end
  end

  defp backend_setting do
    EvoGit.Config.resolve([:sandbox, :backend]) || :auto
  end

  defp unisolated_reason(:disabled, _backend_setting) do
    "sandbox disabled by configuration ([sandbox] mode = \"disabled\"): " <>
      "agent commands run UNISOLATED"
  end

  defp unisolated_reason(:auto, :auto) do
    "no OS-level sandbox available on #{platform_name()} " <>
      "([sandbox] mode = \"auto\", [sandbox] backend = \"auto\"): " <>
      "agent commands run UNISOLATED (no filesystem isolation, no resource limits)"
  end

  defp unisolated_reason(mode, backend_setting) do
    "NO OS-LEVEL ISOLATION on #{platform_name()}: " <>
      "[sandbox] mode = \"#{mode}\" and [sandbox] backend = \"#{backend_setting}\" " <>
      "demand a sandbox, but no OS-level backend is usable here, so agent commands " <>
      "run UNISOLATED (no filesystem isolation, no resource limits). " <>
      "Fix: install/enable that backend, or set " <>
      "[sandbox] mode = \"disabled\" to accept direct execution."
  end

  defp platform_name, do: Platform.os() |> to_string()

  @doc """
  Runs a command through the sandbox backend.

  On Linux, uses `systemd-run` with full isolation. On macOS, uses `sandbox-exec`
  with filesystem isolation. On Windows, runs commands directly.

  Emits the once-per-BEAM unisolated warning through `warn_if_unisolated/0` when
  isolation was demanded but no backend provides any.

  ## Parameters

  - `cwd` - The working directory for the command
  - `executable` - The executable to run
  - `args` - List of arguments to pass to the executable (default: [])
  - `repo_root` - Optional path to the git repository root

  ## Returns

  `{output :: String.t(), exit_code :: non_neg_integer()}`

  A VCT WORKSPACE run (`Process.get(:workspace_members)` non-empty) gets the
  positive grant `write_roots: [member worktree …, workspace dir]` +
  `git_metadata_dir: [member git dir …, vct root git metadata dir]` +
  `workspace_write_paths: [workspace dir]` through the OPTIONAL `run/5`; an
  ordinary process keeps the 4-arity call.
  """
  @spec run(String.t(), String.t(), [String.t()], String.t() | nil) ::
          {String.t(), non_neg_integer()}
  def run(cwd, executable, args \\ [], repo_root \\ nil) do
    warn_if_unisolated()
    resolved = EvoGit.Executable.resolve(executable)
    backend = backend()

    case process_spec_opts() do
      :none ->
        backend.run(cwd, resolved, args, repo_root)

      {_kind, spec_opts} ->
        maybe_warn_read_only_cwd(backend)
        run_with_spec_opts(backend, cwd, resolved, args, repo_root, spec_opts)
    end
  end

  @doc """
  Runs a command with timeout through the sandbox, recovering partial output on timeout.

  Unlike `run/4`, this function supports a timeout: if the command does not
  complete within the given timeout, any partial output written to stdout/stderr
  up to that point is recovered and returned.

  ## Parameters

  - `cwd` - The working directory for the command
  - `executable` - The executable to run
  - `args` - List of arguments to pass to the executable (default: [])
  - `repo_root` - Optional path to the git repository root
  - `timeout` - Timeout in milliseconds (positive integer)
  - `max_bytes` - Maximum output size in bytes before truncation (nil = no limit).
    When set and the output exceeds this size, only the first and last portions
    are read from disk to avoid loading large files into memory.
  - `opts` - Keyword list of observability options (default: `[]`). The only key
    this layer defines is `:execution_id` — the `"proc-<n>"` record created by
    `EvoGit.ProcessManager.track/3` that the backend attaches its real OS handle
    to as soon as that identity is known. Tracking is best-effort and
    observability-only: it never changes the command, its output or its exit
    status, and a backend that does not implement the 7-arity callback is simply
    called with the 6-arity form.
    The SPEC inputs `:write_roots`, `:read_only_cwd` and `:git_metadata_dir`
    (see `EvoGit.Sandbox.Spec`) are forwarded to the backend as well, so a
    caller can narrow the policy itself. A VCT WORKSPACE run
    (`Process.get(:workspace_members)` non-empty) gets its caller-supplied
    `:write_roots`/`:git_metadata_dir` REPLACED by the member worktree roots plus
    the workspace directory and their git metadata dirs plus the VCT root
    repository's metadata dir, with `:workspace_write_paths` added for the macOS
    narrowing (see the moduledoc); an ordinary process's `opts` list is passed
    through UNCHANGED.

  ## Returns

  - `{:ok, output, exit_code}` — command completed within timeout
  - `{:timeout, partial_output}` — command timed out; partial_output is a string
    that may be empty if nothing was written before the timeout
  """
  @spec run_with_partial(
          String.t(),
          String.t(),
          [String.t()],
          String.t() | nil,
          pos_integer(),
          integer() | nil,
          keyword()
        ) ::
          {:ok, String.t(), non_neg_integer()} | {:timeout, String.t()}
  def run_with_partial(
        cwd,
        executable,
        args \\ [],
        repo_root \\ nil,
        timeout,
        max_bytes \\ nil,
        opts \\ []
      ) do
    warn_if_unisolated()
    backend = backend()
    resolved = EvoGit.Executable.resolve(executable)

    opts =
      case process_spec_opts() do
        :none ->
          opts

        {kind, spec_opts} ->
          maybe_warn_read_only_cwd(backend)
          merge_spec_opts(opts, kind, spec_opts)
      end

    if Code.ensure_loaded?(backend) and function_exported?(backend, :run_with_partial, 7) do
      backend.run_with_partial(cwd, resolved, args, repo_root, timeout, max_bytes, opts)
    else
      backend.run_with_partial(cwd, resolved, args, repo_root, timeout, max_bytes)
    end
  end

  @doc "Ensures the sandbox backend is initialized (e.g., creates systemd slice)."
  @spec ensure_initialized() :: :ok | {:error, term()}
  def ensure_initialized do
    backend().ensure_initialized()
  end

  @doc """
  Starts a command in a **detached** process that outlives the caller.

  This is the ONE detached entry point, answered for EVERY backend: callers never
  branch on `backend/0` themselves. `EvoGit.Sandbox.Background` picks how a
  detached process is represented on the running platform (a transient systemd
  unit where available, a raw port elsewhere).

  `EvoGit.Sandbox.Behaviour` is deliberately NOT extended with this capability:
  the behaviour is the FOREGROUND `run/4` / `run_with_partial/6` contract, and a
  mandatory detached callback would break every backend for a capability only
  some of them implement natively.

  ## Parameters

  `spec` is a map with:

    * `:command` — the shell command line to run
    * `:cwd` — the working directory for the command
    * `:output_path` — the file the backend directs stdout/stderr to
    * `:job_id` — stable identifier, used in any unit/process name
    * `:tmpdir` (optional) — the effective `TMPDIR` value, resolved by the
      CALLER; absent/`nil` falls back to `EvoGit.Sandbox.resolve_tmpdir/0`
    * `:task_tmpdir` (optional) — the managed per-task dir to grant writable
      access, resolved by the CALLER; absent/`nil` means "no grant"

  The two optional values exist because a detached command is spawned by the
  long-lived `EvoGit.BackgroundJobs` registry, which does not carry the
  per-task tmpdir seam: the caller resolves them in the per-task process and
  threads them through, so a background job agrees with its task's foreground
  executions (`EvoGit.Sandbox.Background` documents the consumption points).

  ## Returns

    * `{:ok, handle}` — where `handle` is
      `%{kind: :unit, unit: String.t(), backend: module(), port: port() | nil, pending_exit_code: integer() | nil}`
      (the `systemd-run --wait` client port is the job's exit OBSERVER — see
      `EvoGit.Sandbox.Background`) or
      `%{kind: :port, port: port(), os_pid: integer() | nil, backend: module()}`
    * `{:error, reason}` — the detached process could not be started
  """
  @spec spawn_detached(%{
          required(:command) => String.t(),
          required(:cwd) => String.t(),
          required(:output_path) => String.t(),
          required(:job_id) => String.t(),
          optional(:tmpdir) => String.t() | nil,
          optional(:task_tmpdir) => String.t() | nil
        }) :: {:ok, map()} | {:error, term()}
  def spawn_detached(spec) do
    warn_if_unisolated()
    EvoGit.Sandbox.Background.spawn(spec)
  end

  @doc """
  Stops a detached process started by `spawn_detached/1`.

  Idempotent from the caller's point of view: killing an already-exited job is
  not an error condition the caller must handle specially (the backend reports
  `:ok` when there is nothing left to stop).
  """
  @spec kill_detached(map()) :: :ok | {:error, term()}
  def kill_detached(handle) do
    EvoGit.Sandbox.Background.kill(handle)
  end

  @doc """
  Reports whether a detached process started by `spawn_detached/1` is still alive.

  Returns `{:running, nil}`, `{:exited, exit_code | nil}` or `{:unknown, nil}`
  when the backend cannot tell. `:unknown` must NOT be read as "still running"
  forever: completion normally arrives as the handle's observer port
  `{:exit_status, code}` message, and `EvoGit.BackgroundJobs` settles a job that
  stays `:unknown` beyond a bounded grace as terminally failed instead of
  leaving it live.
  """
  @spec detached_status(map()) ::
          {:running, nil} | {:exited, integer() | nil} | {:unknown, nil}
  def detached_status(handle) do
    EvoGit.Sandbox.Background.status(handle)
  end

  @doc """
  Resolves the writable `TMPDIR` value for use inside the sandbox.

  When a managed **per-task** tmpdir is installed on the current process
  (`EvoGit.TaskTmpdir.current/0` — set by the agent runner and re-installed by
  the tool-dispatch layer in every spawned tool task), that path is returned
  DIRECTLY, bypassing the "must be under `Platform.tmp_paths/0`" check below —
  the per-task dir may live under a custom base or a repository (both are made
  writable by the backends, see `EvoGit.Sandbox.Helpers`).

  Otherwise the legacy constant-resolution applies. Returns a path based on
  `Platform.tmp_paths/0`:

    * If `$TMPDIR` is unset, falls back to the first entry of `Platform.tmp_paths/0`
      (e.g. `/tmp` on Linux/macOS).
    * If `$TMPDIR` is set, keeps it only when its expanded path exists AND is equal
      to, or a subdirectory of, one of the `Platform.tmp_paths/0` entries.
      Otherwise falls back to the first entry.

  This prevents forwarding a `TMPDIR` that the sandbox profile does not cover
  (e.g. macOS `/var/folders/...`) or that points to a non-existent directory.
  The original system tmp dirs (`/tmp`, `/var/tmp`, Windows temp) remain fully
  writable inside the sandbox regardless — the per-task dir is an ADDITIONAL
  writable path + a `TMPDIR` override, never a replacement.
  """
  @spec resolve_tmpdir() :: String.t()
  def resolve_tmpdir do
    case EvoGit.TaskTmpdir.current() do
      path when is_binary(path) -> path
      _ -> system_tmpdir()
    end
  end

  # The legacy per-BEAM constant resolution (used when no per-task tmpdir is
  # installed on the calling process).
  defp system_tmpdir do
    tmp_paths = Platform.tmp_paths()
    default = List.first(tmp_paths)

    case System.get_env("TMPDIR") do
      nil ->
        default

      raw ->
        expanded = Platform.safe_expand(raw)

        if File.exists?(expanded) and under_any?(expanded, tmp_paths) do
          expanded
        else
          default
        end
    end
  end

  # --- VCT workspace run (writable member worktrees) --------------------------
  #
  # The structural spec GRANT for a VCT WORKSPACE run: the calling process
  # carries `Process.get(:workspace_members)` — one `%{id, path, worktree}` map per
  # member repository (repo root + that agent's member worktree) — the ONE
  # canonical carrier. The session/worker process installs it in
  # `EvoGit.Agent.Session.WorkspaceInstall`, and `EvoGit.ToolRuntime.Executor`
  # re-installs the SAME shape inside every spawned tool task (a spawned task has
  # an empty process dictionary), so foreground shells, `run_with_partial/7`
  # background reads and skill scripts all reach this grant. The run's cwd is
  # `workspaces/<slug>` INSIDE the agent's own git worktree of the VCT root
  # repository, holding member symlinks and the workspace's own `CONTEXT.md` (a
  # regular file tracked by the VCT repository) — a real directory that must be
  # writable for that CONTEXT.md commit to land.
  #
  #   * `write_roots` = each member worktree path, in MEMBER ORDER, followed by
  #     the workspace directory itself, deduplicated. The VCT ROOT repository is
  #     deliberately ABSENT (read-only), and so is every real repository working
  #     tree — only the isolated member worktrees and this run's workspace
  #     directory are writable.
  #   * `git_metadata_dir` = the git metadata dir of each member worktree, derived
  #     by the SAME `EvoGit.Sandbox.Helpers.git_metadata_dir/2` the spec uses, so
  #     a linked worktree (`.git` is a `gitdir:` FILE) yields its repository's
  #     COMMON dir (objects/refs/logs/config live there). Nils are dropped.
  #     PLUS the VCT ROOT repository's git metadata (`<vct root>/.git`, which also
  #     holds `.git/worktrees/<name>`): the workspace's own `CONTEXT.md` commit
  #     runs `git` from the workspace directory inside that worktree, so the
  #     grant must keep that repository's metadata writable — while the REST of
  #     the VCT tree stays denied.
  #   * `workspace_write_paths` = the workspace's OWN directory inside the
  #     worktree (its CONTEXT.md anchor), which macOS renders as the whole genesis
  #     grant for a workspace spec INSTEAD of the config/data dirs — so a shell
  #     can reach this run's context path and nothing else. The key is ALWAYS
  #     present on a grant (an empty list when the anchor is unknown), so the
  #     macOS narrowing is a property of the grant, never of an incidental
  #     process-dictionary entry.
  #
  # `[]` for an ordinary process (and whenever no member yields a worktree), which
  # keeps every dispatch path byte-identical: no extra option key, no changed
  # argument list.
  defp workspace_spec_opts do
    case Process.get(:workspace_members) do
      members when is_list(members) and members != [] ->
        member_roots =
          members
          |> Enum.map(&member_worktree/1)
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        if member_roots == [] do
          []
        else
          workspace_paths = workspace_write_paths()

          git_metadata_dirs =
            members
            |> Enum.map(&member_git_metadata_dir/1)
            |> Enum.filter(&is_binary/1)
            |> Enum.uniq()
            |> Kernel.++(vct_root_git_metadata_dirs())
            |> Enum.uniq()

          [
            write_roots: Enum.uniq(member_roots ++ workspace_paths),
            git_metadata_dir: git_metadata_dirs,
            workspace_write_paths: workspace_paths
          ]
        end

      _other ->
        []
    end
  end

  # The member's worktree path. The runner installs ATOM-keyed maps; a STRING-keyed
  # map is accepted too so a JSON/term round-trip cannot silently drop the grant.
  # Anything else (a malformed entry) yields `nil` and is filtered out.
  defp member_worktree(%{worktree: path}) when is_binary(path), do: path
  defp member_worktree(%{"worktree" => path}) when is_binary(path), do: path
  defp member_worktree(_member), do: nil

  # The member repository ROOT (`base` for the git metadata resolution), same
  # atom/string tolerance as `member_worktree/1`.
  defp member_repo_root(%{path: path}) when is_binary(path), do: path
  defp member_repo_root(%{"path" => path}) when is_binary(path), do: path
  defp member_repo_root(_member), do: nil

  defp member_git_metadata_dir(member) do
    case member_worktree(member) do
      worktree when is_binary(worktree) ->
        EvoGit.Sandbox.Helpers.git_metadata_dir(worktree, member_repo_root(member))

      _other ->
        nil
    end
  end

  # The VCT ROOT repository's git metadata dir (`<vct root>/.git`): a workspace
  # context commit runs `git` from the workspace directory INSIDE a linked
  # worktree of that repository, so git writes `<vct root>/.git` (objects/refs)
  # and `<vct root>/.git/worktrees/<name>` and needs both writable even though
  # the rest of the VCT tree stays denied. The root comes from `vct_root/0`
  # (already accepted only when it is a real directory); anything else yields no
  # entry.
  defp vct_root_git_metadata_dirs do
    case vct_root() do
      root when is_binary(root) and root != "" ->
        case EvoGit.Sandbox.Helpers.git_metadata_dir(root, root) do
          dir when is_binary(dir) and dir != "" -> [dir]
          _none -> []
        end

      _absent ->
        []
    end
  end

  # The VCT root repository path, in preference order: the fact the run already
  # installed (`:vct_root`), then the worktree root implied by the workspace
  # directory (`<root>/.genesis/workers/…`), then the total
  # `EvoGit.VCT.root_dir/0`. Only a real directory is accepted, so a missing or
  # stale fact lowers the grant instead of raising.
  defp vct_root do
    [Process.get(:vct_root), context_root_vct_root(), EvoGit.VCT.root_dir()]
    |> Enum.find(&vct_root?/1)
  end

  defp vct_root?(path), do: is_binary(path) and path != "" and File.dir?(path)

  defp context_root_vct_root do
    case Process.get(:workspace_context_root) do
      root when is_binary(root) and root != "" ->
        case String.split(root, "/.genesis/workers/", parts: 2) do
          [vct_root, _rest] when vct_root != "" -> vct_root
          _other -> nil
        end

      _absent ->
        nil
    end
  end

  # The workspace's OWN directory inside the VCT worktree (its CONTEXT.md
  # anchor), granted by macOS as the single genesis-scoped write path of a
  # workspace spec and appended to `write_roots` so the CONTEXT.md commit lands.
  defp workspace_write_paths do
    case Process.get(:workspace_context_root) do
      root when is_binary(root) and root != "" -> [root]
      _absent -> []
    end
  end

  # The process-scoped spec inputs: `:none` (an ordinary process — every dispatch
  # stays byte-identical) or `{:grant, opts}` (a VCT WORKSPACE run — writable
  # member worktrees).
  defp process_spec_opts do
    case workspace_spec_opts() do
      [] -> :none
      grant -> {:grant, grant}
    end
  end

  # `EvoGit.Sandbox.None` performs no filesystem isolation at all, so it cannot
  # honour a read-only cwd spec OR a member-worktree grant: the degradation is
  # stated ONCE per BEAM by the backend's own latch instead of being silently
  # assumed. Every renderer backend enforces the spec natively and needs no notice.
  defp maybe_warn_read_only_cwd(EvoGit.Sandbox.None), do: EvoGit.Sandbox.None.warn_read_only_cwd()
  defp maybe_warn_read_only_cwd(_backend), do: :ok

  # `run/5` is an OPTIONAL backend capability (like `run_with_partial/7`): a
  # backend that does not implement it is called through the mandatory `run/4`,
  # so no backend breaks for a capability only the renderers offer.
  defp run_with_spec_opts(backend, cwd, resolved, args, repo_root, spec_opts) do
    if Code.ensure_loaded?(backend) and function_exported?(backend, :run, 5) do
      backend.run(cwd, resolved, args, repo_root, spec_opts)
    else
      backend.run(cwd, resolved, args, repo_root)
    end
  end

  # Applies the process-scoped spec inputs to a caller's `opts`: the positive
  # GRANT of a workspace run, where the member worktree roots plus the workspace
  # directory REPLACE a caller-supplied `:write_roots` (the member git metadata
  # dirs plus the VCT root's replace `:git_metadata_dir`, and
  # `:workspace_write_paths` narrows the macOS genesis grant to the workspace's
  # own context path). `read_only_cwd` is NOT forced for a grant — the explicit
  # root list already leaves the rest of the VCT worktree read-only and never
  # names the VCT root repository — and every other key (observability such as
  # `:execution_id`) is preserved untouched.
  defp merge_spec_opts(opts, :grant, spec_opts) do
    Enum.reduce(spec_opts, opts, fn {key, value}, acc -> Keyword.put(acc, key, value) end)
  end

  # Returns the backend module selected by platform capability detection
  # (`EvoGit.Platform.sandbox_backend/0`): systemd-run first, then bwrap,
  # then sandbox-exec, then no sandbox.
  defp platform_backend do
    case Platform.sandbox_backend() do
      :systemd_run -> EvoGit.Sandbox.Linux
      :bwrap -> EvoGit.Sandbox.Bwrap
      :sandbox_exec -> EvoGit.Sandbox.MacOS
      :none -> EvoGit.Sandbox.None
    end
  end

  # Returns true when `path` is equal to, or a subdirectory of, one of `prefixes`.
  # Uses `prefix <> "/"` so that `/tmpfoo` does NOT match the `/tmp` prefix.
  defp under_any?(path, prefixes) do
    Enum.any?(prefixes, fn prefix ->
      EvoGit.Platform.path_under?(path, prefix)
    end)
  end
end
