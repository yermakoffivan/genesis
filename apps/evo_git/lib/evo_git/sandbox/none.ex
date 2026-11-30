defmodule EvoGit.Sandbox.None do
  @moduledoc """
  No-op sandbox backend for Windows and other unsupported platforms.

  All commands run directly without any sandboxing. When the Nix dev
  environment is active (enabled via config + available `nix` binary +
  `flake.nix` + successful dev-env build), commands are run inside the
  cached dev environment (sourced via `bash -c`) so that LLM-generated
  tool calls have access to the tools and environment defined in the
  user's Nix flake.

  On Windows there is still no OS-level isolation (no Job Objects, no
  AppContainer, no resource limits, no network isolation); the one hardening
  provided is that `run_with_partial/7` kills the entire process tree on
  timeout via `taskkill /T /F` (a bare `Task.shutdown/1` would only reach the
  direct child). On Unix the same call spawns through a directly owned port, so
  the timeout kills the process tree there too. See `run_with_partial/7` for
  details.

  The managed per-task tmpdir (`EvoGit.TaskTmpdir` / `EvoGit.Sandbox.resolve_tmpdir/0`)
  is EXPORTED to spawned commands as `TMPDIR`/`TMP`/`TEMP` when a task
  installs one (via the shared `EvoGit.Sandbox.Helpers.temp_env_vars/0`, on
  every execution path). This backend still performs NO isolation and NO
  writable-path gating: because there is no filesystem isolation, sandboxed
  commands keep the user's own filesystem permissions, and the always-writable
  system tmp dirs stay fully accessible — the exported managed dir is an
  ADDITIONAL env override, never a replacement.

  A READ-ONLY working directory (a VCT virtual node) therefore cannot be
  enforced here at all: the tool layer is the only barrier, so a caller that
  resolves this backend for one calls `warn_read_only_cwd/0` and gets exactly
  one explanatory line instead of a silent downgrade. The dispatch layer
  (`EvoGit.Sandbox.run/4` / `run_with_partial/7`) is that caller: it narrows
  every command of a process marked `Process.get(:virtual_node) == true` to a
  read-only spec and, on THIS backend, emits the notice — `run/5` accepts the
  same spec inputs and ignores them, because there is no isolation to narrow.
  The SAME notice covers a VCT WORKSPACE run (`Process.get(:workspace_members)`):
  the member worktrees are WRITABLE by the tools but protected only by them, and
  the workspace view directory is not OS-protected either.
  """

  @behaviour EvoGit.Sandbox.Behaviour

  require Logger

  alias EvoGit.{Nix, Sandbox.Helpers}

  # One-time (per BEAM) latch for the "read-only working directory is
  # tool-enforced only here" notice — the same `:persistent_term` shape as
  # `EvoGit.Sandbox.warn_if_unisolated/0`.
  @read_only_notice_key {__MODULE__, :read_only_cwd_notice_emitted}

  @doc "Always returns false — no sandbox available."
  @spec enabled?() :: false
  def enabled?, do: false

  @doc "No initialization needed."
  @spec ensure_initialized() :: :ok
  def ensure_initialized, do: :ok

  @doc """
  The one-line notice for a read-only / granted working directory on this backend.

  A read-only working directory (a VCT virtual node: reads anywhere, writes
  nowhere inside the node) is enforced by the TOOL layer here, never by the OS
  — this backend applies no filesystem isolation at all, so the sandbox cannot
  honour a `write_roots: []` spec. The rendering callers
  (`EvoGit.Sandbox.{Linux,Bwrap,MacOS}`) enforce it natively; a caller that
  resolves THIS backend for a read-only cwd calls `warn_read_only_cwd/0` so the
  degradation is stated once instead of being silently assumed.

  A VCT WORKSPACE run shares the notice: its per-member worktree write roots are
  honoured by the tools only (there is no OS-level sandbox to protect — or to
  CONTAIN — them), and the read-only workspace view directory is equally
  tool-enforced. The wording names both cases so it never claims the whole
  working directory is OS-protected.
  """
  @spec read_only_reason() :: String.t()
  def read_only_reason do
    "Sandbox: a read-only working directory (virtual node) and a workspace run's " <>
      "read-only view directory are tool-enforced only on #{EvoGit.Platform.os()}: " <>
      "this platform has no OS-level sandbox, so nothing below the tool layer " <>
      "prevents a write there; a workspace run's member worktrees are WRITABLE by " <>
      "the tools but equally PROTECTED only by them"
  end

  @doc """
  Logs `read_only_reason/0` exactly ONCE per BEAM (latched in
  `:persistent_term`, mirroring `EvoGit.Sandbox.warn_if_unisolated/0`).

  Total: a diagnostic must never break the command it describes — always `:ok`.
  """
  @spec warn_read_only_cwd() :: :ok
  def warn_read_only_cwd do
    if :persistent_term.get(@read_only_notice_key, false) do
      :ok
    else
      :persistent_term.put(@read_only_notice_key, true)
      Logger.warning(read_only_reason())
      :ok
    end
  end

  @doc false
  # Clears the once-only notice latch; tests only (a latched notice must not
  # leak across test cases).
  @spec reset_read_only_warning() :: :ok
  def reset_read_only_warning do
    case :persistent_term.get(@read_only_notice_key, nil) do
      nil -> :ok
      _ -> :persistent_term.erase(@read_only_notice_key)
    end
  end

  @doc "Runs command directly, optionally inside the cached nix dev env when active."
  @spec run(String.t(), String.t(), [String.t()], String.t() | nil) ::
          {String.t(), non_neg_integer()}
  def run(cwd, executable, args \\ [], _repo_root \\ nil) do
    if EvoGit.Platform.windows?() do
      run_windows(cwd, executable, args)
    else
      run_unix(cwd, executable, args)
    end
  end

  @doc """
  The OPTIONAL `run/5` capability, for a caller that threads spec inputs.

  This backend applies NO filesystem isolation and NO writable-path gating, so
  `:write_roots` / `:read_only_cwd` / `:git_metadata_dir` have nothing to
  narrow or grant here and are deliberately IGNORED: the read-only working
  directory of a VCT virtual node and a workspace run's per-member worktree
  write roots are tool-enforced only, and the DISPATCHER states that degradation
  by calling `warn_read_only_cwd/0`. The capability exists so
  `EvoGit.Sandbox.run/4` can take one uniform optional-arity path for every
  backend.
  """
  @spec run(String.t(), String.t(), [String.t()], String.t() | nil, keyword()) ::
          {String.t(), non_neg_integer()}
  def run(cwd, executable, args, repo_root, _opts) do
    run(cwd, executable, args, repo_root)
  end

  defp run_unix(cwd, executable, args) do
    {exec, exec_args} =
      if Nix.active?() do
        Nix.wrap_command(executable, args)
      else
        {executable, args}
      end

    # Wrap in bash with stdin redirected from /dev/null so commands like rg
    # that read stdin on missing args get immediate EOF instead of hanging.
    wrapped_cmd = Helpers.build_shell_command(exec, exec_args) <> " < /dev/null"

    # Inject LC_ALL=C and GIT_EDITOR=<true path> for git commands so that
    # automated operations that may open an interactive editor (e.g.
    # `git merge --continue`, rebase, am, commit) never block. Detection uses
    # the ORIGINAL executable param (before nix/bash wrapping). The managed
    # per-task tmpdir (when installed) is exported as TMPDIR/TMP/TEMP on every
    # path — see `Helpers.temp_env_vars/0`.
    if EvoGit.GitEnv.git_command?(executable) do
      System.cmd("bash", ["-c", wrapped_cmd],
        cd: cwd,
        stderr_to_stdout: true,
        env: EvoGit.GitEnv.git_env_list(cwd) ++ Helpers.temp_env_vars()
      )
    else
      System.cmd("bash", ["-c", wrapped_cmd],
        cd: cwd,
        stderr_to_stdout: true,
        env: Helpers.temp_env_vars()
      )
    end
  end

  defp run_windows(cwd, executable, args) do
    # On Windows, System.cmd passes args as an array (no shell injection risk),
    # so we call the executable directly without a shell wrapper. This avoids the
    # need for shell escaping and avoids PowerShell's lack of input redirection
    # (the `<` operator is reserved and throws a parser error).
    #
    # Defense-in-depth: legacy direct callers may still pass `["-Command", cmd]`
    # to powershell/pwsh; transform to the canonical `-EncodedCommand` invocation
    # (see EvoGit.Powershell). Already-encoded args and non-PowerShell
    # executables (bash/git) pass through unchanged — never double-transformed.
    args =
      case EvoGit.Powershell.transform_args(executable, args) do
        {:ok, new_args} -> new_args
        :error -> args
      end

    {output, exit_code} =
      if EvoGit.GitEnv.git_command?(executable) do
        System.cmd(executable, args,
          cd: cwd,
          stderr_to_stdout: true,
          env: EvoGit.GitEnv.git_env_list(cwd) ++ Helpers.temp_env_vars()
        )
      else
        System.cmd(executable, args,
          cd: cwd,
          stderr_to_stdout: true,
          env: Helpers.temp_env_vars()
        )
      end

    # Defensive BOM-aware decode — idempotent, passthrough-safe for
    # UTF-8/ASCII/binary output.
    {EvoGit.Powershell.decode_output(output), exit_code}
  end

  @doc """
  Runs a command with timeout, recovering partial output on timeout via temp-file redirection.

  Unlike `run/4` which uses blocking `System.cmd/3` and loses all output on timeout,
  this function redirects stdout/stderr to a temp file. If the timeout fires, the
  partial output written so far can still be read from the temp file.

  On Windows the implementation differs: output is accumulated in memory (no temp
  file), and on timeout the **entire process tree** is killed via `taskkill /T /F`
  (not just the direct child, which is all that `Task.shutdown/1` can reach), with
  the partial output accumulated so far returned.

  `opts` is the observability option list (only `:execution_id` is defined): both
  paths attach a handle carrying the owned port's real OS pid (`:windows` there,
  `:posix` on Unix via `Helpers.run_task_with_partial/9`), so foreground
  executions are observable and controllable on this backend too.

  Returns:
    * `{:ok, output, exit_code}` — command completed within timeout
    * `{:timeout, partial_output}` — command timed out; partial_output may be empty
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
        _repo_root \\ nil,
        timeout,
        max_bytes \\ nil,
        opts \\ []
      )
      when is_list(args) and is_integer(timeout) and timeout > 0 do
    if EvoGit.Platform.windows?() do
      run_with_partial_windows(cwd, executable, args, timeout, max_bytes, opts)
    else
      run_with_partial_unix(cwd, executable, args, timeout, max_bytes, opts)
    end
  end

  @doc """
  Resolves an executable path for direct port/process spawning.

  Binary-safe replacement for raw `:os.find_executable/1`, which raises
  `ArgumentError` on Elixir BINARY input on OTP 27+ (`os.erl:verify_executable/3`
  does `Name ++ ".exe"` where `".exe"` is a charlist — `binary ++ charlist`
  fails). `System.find_executable/1` converts to a charlist internally and never
  hits that bug, so this function is built on it.

  Resolution order:
    * input normalized to a string (`to_string/1` — handles charlists too);
    * absolute path → returned as-is when it is a regular file, else `nil`;
    * Windows → `System.find_executable/1` first, then known PowerShell install
      locations when the PATH lookup misses for `"powershell"`/`"pwsh"` (they
      often live outside PATH);
    * other platforms → `System.find_executable/1` (returns `nil` when not found).

  Returns `nil` when the executable cannot be resolved; callers raise
  `:enoent` to preserve `System.cmd/3` semantics.
  """
  @spec resolve_executable(String.t() | charlist()) :: String.t() | nil
  def resolve_executable(executable) do
    name = to_string(executable)

    cond do
      Path.type(name) == :absolute ->
        if File.regular?(name), do: name, else: nil

      EvoGit.Platform.windows?() ->
        resolve_windows_executable(name)

      true ->
        System.find_executable(name)
    end
  end

  # Windows PATH lookup with known-location fallbacks for powershell/pwsh, which
  # are commonly installed outside PATH (e.g. Windows PowerShell under WINDIR or
  # PowerShell 7 under ProgramFiles).
  defp resolve_windows_executable(name) do
    case System.find_executable(name) do
      nil when name in ["powershell", "pwsh"] ->
        powershell_fallback_paths() |> Enum.find(&File.regular?/1)

      result ->
        result
    end
  end

  # Known PowerShell install locations, in priority order. WINDIR/ProgramFiles
  # may be unset in odd environments; sensible defaults keep the fallback working.
  defp powershell_fallback_paths do
    [
      Path.join(
        System.get_env("WINDIR", "C:\\Windows"),
        "System32\\WindowsPowerShell\\v1.0\\powershell.exe"
      ),
      Path.join(System.get_env("ProgramFiles", "C:\\Program Files"), "PowerShell\\7\\pwsh.exe"),
      Path.join(System.get_env("ProgramW6432", "C:\\Program Files"), "PowerShell\\7\\pwsh.exe"),
      Path.join(
        System.get_env("ProgramFiles(x86)", "C:\\Program Files (x86)"),
        "PowerShell\\7\\pwsh.exe"
      )
    ]
  end

  defp run_with_partial_unix(cwd, executable, args, timeout, max_bytes, opts) do
    tmpfile = Helpers.partial_output_tmpfile()

    wrapped_cmd = Helpers.build_redirected_command(executable, args, tmpfile)

    # Detect git on the ORIGINAL executable (before we wrap it in bash)
    is_git = EvoGit.GitEnv.git_command?(executable)

    {exec, exec_args} =
      if Nix.active?() do
        Nix.wrap_command("bash", ["-c", wrapped_cmd])
      else
        {"bash", ["-c", wrapped_cmd]}
      end

    git_env =
      if(is_git, do: EvoGit.GitEnv.git_env_list(cwd), else: []) ++ Helpers.temp_env_vars()

    # `Helpers.run_task_with_partial/9` spawns the child through a directly
    # owned port and publishes its real OS pid to the tracked execution
    # (`:execution_id`), so the record is observable (stats) and controllable
    # (pause/resume/signal); its timeout kills the whole process tree.
    Helpers.run_task_with_partial(
      exec,
      exec_args,
      cwd,
      git_env,
      timeout,
      tmpfile,
      max_bytes,
      opts,
      __MODULE__
    )
  end

  defp run_with_partial_windows(cwd, executable, args, timeout, max_bytes, opts) do
    # On Windows, System.cmd passes args as an array (no shell injection risk),
    # so we call the executable directly without a shell wrapper. This avoids the
    # need for shell escaping and avoids PowerShell's lack of input redirection
    # (the `<` operator is reserved and throws a parser error).
    #
    # A timeout is needed here, but System.cmd/3 is blocking, and wrapping it in
    # a Task would make Task.shutdown/1 kill only the DIRECT child process — any
    # process tree it spawned (e.g. a cmd.exe or powershell grandchild) would be
    # orphaned and keep running. So instead we open the port ourselves with the
    # options System.cmd uses (binary, exit_status, hide, stderr_to_stdout, args,
    # cd, env). Direct port ownership lets us read the OS PID and, on timeout,
    # kill the WHOLE process tree via `taskkill /T /F` — Windows' built-in tree
    # killer — before returning the partial output.
    #
    # One option differs from System.cmd's own shape: `Port.open/2` requires
    # CHARLISTS for both the name and the value of every `{:env, {name, value}}`
    # pair — a binary anywhere in an env tuple makes the whole option list
    # invalid and `Port.open/2` raises ArgumentError ("invalid option in list").
    # System.cmd/3 converts env pairs itself, so only a raw port needs this;
    # `Helpers.port_env/1` converts our binary env tuples at that boundary.
    #
    # Defense-in-depth: legacy direct callers may still pass `["-Command", cmd]`
    # to powershell/pwsh; transform to the canonical `-EncodedCommand` invocation
    # (see EvoGit.Powershell). Already-encoded args (from Platform.shell_args/1)
    # and non-PowerShell executables (bash/git) pass through unchanged.
    args =
      case EvoGit.Powershell.transform_args(executable, args) do
        {:ok, new_args} -> new_args
        :error -> args
      end

    is_git = EvoGit.GitEnv.git_command?(executable)

    git_env =
      if(is_git, do: EvoGit.GitEnv.git_env_list(cwd), else: []) ++ Helpers.temp_env_vars()

    # Resolve the executable with a binary-safe lookup. Raw `:os.find_executable/1`
    # is deliberately avoided: on OTP 27+ (kernel 11.0.3) it raises ArgumentError
    # when given an Elixir BINARY — os.erl:verify_executable/3 does
    # `Name ++ ".exe"` where ".exe" is a charlist, and `binary ++ charlist` fails
    # (e.g. `:erlang.++("c:/Windows/System32/powershell", ~c".exe")`). This crashed
    # run_with_partial_windows/5 and killed the whole agent task. We use
    # `System.find_executable/1` instead (it converts to a charlist internally, so
    # it never hits that bug), plus Windows known-location fallbacks for
    # powershell/pwsh, which often live outside PATH. Absolute paths are used
    # as-is; a nil result keeps System.cmd semantics via :erlang.error(:enoent).
    exec =
      case resolve_executable(executable) do
        nil -> :erlang.error(:enoent, [executable, args, cwd])
        resolved -> resolved
      end

    port =
      Port.open(
        {:spawn_executable, exec},
        [:binary, :exit_status, :hide, :stderr_to_stdout] ++
          [{:args, args}, {:cd, cwd}, {:env, Helpers.port_env(git_env)}]
      )

    os_pid = Helpers.wait_for_os_pid(port)

    # `:undefined` (the pid never materialized) is normalized to `nil` by
    # `Handle.new/2`: the execution stays `:running` with degraded stats.
    Helpers.attach_execution(opts, :windows, os_pid: os_pid, backend: __MODULE__)

    collect_windows_output(port, [], timeout, max_bytes, os_pid, opts)
  end

  defp collect_windows_output(port, acc, timeout, max_bytes, os_pid, opts) do
    receive do
      {^port, {:data, data}} ->
        collect_windows_output(port, [data | acc], timeout, max_bytes, os_pid, opts)

      {^port, {:exit_status, exit_code}} ->
        output =
          acc
          |> Enum.reverse()
          |> IO.iodata_to_binary()
          |> EvoGit.Powershell.decode_output()

        Helpers.record_exit(opts, exit_code)
        {:ok, Helpers.truncate_output(output, max_bytes), exit_code}
    after
      timeout ->
        kill_windows_tree(os_pid)
        Helpers.close_port(port)
        Helpers.drain_port_messages(port)
        Helpers.record_timeout(opts)

        partial =
          acc
          |> Enum.reverse()
          |> IO.iodata_to_binary()
          |> EvoGit.Powershell.decode_output()

        {:timeout, Helpers.truncate_output(partial, max_bytes) <> "\n[TRUNCATED due to timeout]"}
    end
  end

  # `taskkill /T` walks the whole descendant tree; `/F` forces termination. The
  # result is ignored: the direct process may already have exited on its own
  # (taskkill then reports "process not found", which is harmless).
  defp kill_windows_tree(os_pid) when is_integer(os_pid) do
    System.cmd("taskkill", ["/PID", Integer.to_string(os_pid), "/T", "/F"],
      stderr_to_stdout: true
    )

    :ok
  end

  defp kill_windows_tree(_), do: :ok
end
