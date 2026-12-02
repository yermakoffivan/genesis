# Sandbox — Multi-Platform Sandbox Backend

## Intent
Platform-specific sandboxing for agent-executed commands.
`EvoGit.Sandbox` (sibling `lib/evo_git/sandbox.ex`) dispatches to the active backend, chosen by `EvoGit.Platform.sandbox_backend/0` from `[sandbox] mode`/`[sandbox] backend`: systemd-run first, then bwrap, then sandbox-exec, then no sandbox in `:auto`.
The target design, P0–P4 plan, non-goals and gotchas live in `../../../docs/platform-sandbox.md`.

## Routing Table
- `../process_manager/` → sibling node (`EvoGit.ProcessManager` + `.Handle`/`.Execution`/`.Control`/`.Stats`): the live-execution registry every backend ATTACHES its real OS handle to and SETTLES with the run's terminal fact; read-only from here.
No child directories — leaf directory (`background.ex`, `behaviour.ex`, `bwrap.ex`, `helpers.ex`, `linux.ex`, `macos.ex`, `nix.ex`, `none.ex`, `spec.ex`).
The dispatcher `lib/evo_git/sandbox.ex` and the test suite `apps/evo_git/test/evo_git/sandbox/` are sibling nodes (read-only from here).

## API Surface
| Module | Description |
|---|---|
| `EvoGit.Sandbox` | Dispatch — `run/4`, `run_with_partial/6,7` (ANY executable + args, no allowlist), `backend/0`, `enabled?/0`, `capabilities/0`, `resolve_tmpdir/0`, `spawn_detached/1` / `kill_detached/1` / `detached_status/1` → `Background`, `backend_reason/0` (operator string; a `[sandbox] mode`-aware "commands run UNISOLATED" explanation when nothing isolates) and `warn_if_unisolated/0` (ONE `Logger.warning` per BEAM via `:persistent_term` `{EvoGit.Sandbox, :unisolated_warning_emitted}`, emitted only when the config DEMANDS isolation — `mode = "enabled"` or an explicit `backend` — while no backend is usable); `@doc false` companions `warning_for/3` + `reset_unisolated_warning/0` |
| `EvoGit.Sandbox.Behaviour` | `enabled?/0`, `ensure_initialized/0`, `run/4`, `run_with_partial/6`, plus the OPTIONAL `run/5` / `run_with_partial/7` (`@optional_callbacks`, spec inputs) |
| `EvoGit.Sandbox.Helpers` | Shared utilities, single definitions: `shell_escape/1` (security-sensitive), `read_tempfile/2`, `system_cmd/2`, `close_port/1` (idempotent), `kill_process_tree/1`, `git_metadata_dir/2`, `parse_gitdir_pointer/3`, `wait_for_os_pid/2`, `drain_port_messages/1`, `partial_output_tmpfile/0`, `resolve_write_paths/3`, `task_tmpdir_path/0`, `temp_env_vars/0,1`, `port_env/1`, `build_shell_command/2`, `build_redirected_command/3`, `run_task_with_partial/9`, `run_tracked_command/7`, `attach_execution/3`, `record_exit/2`, `record_timeout/1`, `sandbox_mode_enabled/1` |
| `EvoGit.Sandbox.Spec` | THE platform-neutral policy — `build(:macos \| :linux \| :bwrap, opts)` → `%Spec{}`; `credential_paths/0` (canonical ordered home-relative list), `default_cache_dirs/0` (13 cache dirs), `backends/0`, `aliases/1`, `resolve_alias/2` (ONE-hop first-component symlink resolution, `:root` is a fixture-tree test seam) — see § One Policy Spec |
| `EvoGit.Sandbox.Background` | Detached execution: `spawn/1`, `kill/1`, `status/1`, `sweep_stale_units/0`; spec = required `:command`/`:cwd`/`:output_path`/`:job_id` plus optional caller-resolved `:tmpdir`/`:task_tmpdir` (`nil` = no grant) |
| `EvoGit.Sandbox.Linux` | systemd-run RENDERER — full sandboxing (`ReadWritePaths`/`InaccessiblePaths`, `ProtectHome`/`ProtectSystem`, security toggles, resource limits, `--slice=evogit`) from `Spec.build(:linux, …)`; keeps ONLY `[:sandbox.linux]`/`[:sandbox.process]` config and nix wrapping |
| `EvoGit.Sandbox.Bwrap` | bubblewrap RENDERER — filesystem-only isolation: `--ro-bind / /` + writable binds + empty-`--tmpfs` deny overlays from `Spec.build(:bwrap, …)`; no slice/unit registry; network retained; `capability/0` probing with `:degraded` fallback; env inherited, git identity via `--setenv` |
| `EvoGit.Sandbox.MacOS` | sandbox-exec RENDERER — SBPL from `Spec.build(:macos, …)`; keeps ONLY the `Library/Keychains` deny-read entry and the SBPL syntax; `generate_profile/3` (+ default-inert `:alias_fun`/`:host_tmpdir` seams) |
| `EvoGit.Sandbox.None` | No-sandbox backend (Windows/unsupported): direct execution, Windows tree-kill via `taskkill /T /F`, PowerShell `-EncodedCommand` transform; `read_only_reason/0` + `warn_read_only_cwd/0` state the tool-enforced posture ONCE per BEAM |
| `EvoGit.Sandbox.Nix` | Standalone dev-env helper (NOT a backend): `nix print-dev-env` caching, `active?/0`, `enabled?/0`; backends consult it to wrap commands and grant nix paths |

## One Policy Spec — `EvoGit.Sandbox.Spec`
Renderers add NO policy: every root, deny list, credential list, cache dir, git metadata dir, tmp path and genesis dir comes from ONE `%Spec{}` built by `Spec.build/2`.
`build/2` is TOTAL: a `nil` repo root, an absent per-task tmpdir and `write_paths: nil | []` are all handled; only a missing `:cwd` raises.
Fields: `backend`, `cwd`, `repo_root`, `home`, `read_roots` (`["/"]`), `write_roots`, `read_only_subpaths`, `deny_paths`, `deny_write_paths`, `credential_paths`, `credential_deny_paths`, `cache_write_paths`, `tmp_paths`, `nix_paths`, `git_metadata_dirs`, `git_metadata_dir` (first dir or `nil`), `task_tmpdir`, `config_dir`, `data_dir`, `workspace_write_paths` (`nil` = ordinary spec), `host_tmpdir`, `git_binary_dir`, `network`, `env`, `max_processes`, `resources`.

### Structural write policy (`:write_roots`, `:read_only_cwd`, `:git_metadata_dir`, `:workspace_write_paths`)
These are a REAL API, not test seams; every other input is a default-inert injection seam.
- `:write_roots` — absolute paths granted recursive WRITE access; ABSENT means `[cwd]` (byte-identical to every historical call), an explicit list WINS, and `[]` means "no writable root".
- `:read_only_cwd` — `true` with no `:write_roots` makes `write_roots` `[]`; it narrows nothing else (tmp dirs, caches and the per-task tmpdir stay writable).
- `:git_metadata_dir` — overrides the derived git metadata write paths; accepts a binary, a list or an explicit `nil`/`[]`; populates `git_metadata_dirs` (deduplicated, non-blank) so a multi-repo agent makes EVERY member worktree's metadata writable, and an explicit `nil`/`[]` grants NONE.
- `:workspace_write_paths` — a VCT WORKSPACE run's genesis-scoped write paths. ABSENT/`nil` = an ordinary spec (renderers keep the full config/data grant, byte-identically); PRESENT (a list, possibly empty) marks a workspace spec and macOS renders EXACTLY that list instead of the config/data dirs. Linux/bwrap never grant the config/data dirs, so the key has no effect there.

## Behaviour Contract
All backends implement `@behaviour EvoGit.Sandbox.Behaviour`; callers use `EvoGit.sandbox_run/4` and never branch on backends.
Backends translate a spec into their mechanism: Linux → `ReadWritePaths`/`InaccessiblePaths`; bwrap → `--bind-try`/`--tmpfs`; macOS → SBPL rules; None → nothing (direct execution).
`EvoGit.Sandbox.Linux` depends on `SandboxProcessRegistry` + `SandboxSlice` (supervised on Linux only); `Bwrap` needs neither (`ensure_initialized/0` a no-op, `--setenv` args precede the command); `MacOS` emits pure SBPL (no `#` comments inside).
No read-only/deny carveout exists for `<repo>/.genesis/`: every agent worktree lives UNDER it, so a blanket deny would break every agent's own cwd.

## Foreground Execution Terminal Fact + Tracking
`run/5`/`run_with_partial/7` accept `:execution_id` (observability only — never changes the command, output or exit status; a backend without the arity is called with the shorter form).
Each backend ATTACHES its real OS handle through `Helpers.attach_execution/3` as soon as the identity is known and SETTLES the terminal fact through `Helpers.record_exit/2` / `record_timeout/1` (one private `finish_execution/3`).
Terminal reasoning (`exit_code`, `reason` → `Execution.status_for_reason/1`) lives in `../process_manager/CONTEXT.md`.

## Detached / Background Execution — `EvoGit.Sandbox.Background`
`spawn/1` picks how a detached process is represented: a transient systemd unit (`--wait` client port is the exit OBSERVER), a raw port (bwrap/macOS/None) or `{:error, reason}`.
`Sandbox.spawn_detached/1` is the ONE entry point; the spec's optional `:tmpdir`/`:task_tmpdir` are resolved by the CALLER (the long-lived registry carries no per-task seam).
Detached units omit `--collect` so a completed unit stays queryable; start failure is recovered from a short start-grace window plus `systemctl show`.

## Configurable Writable Paths — `[sandbox] write_paths`
Unset → `Spec.default_cache_dirs/0` (13 home-relative package-manager/toolchain caches); set (even `[]`) REPLACES the list; entries go through `Helpers.resolve_write_paths/3` (absolute, `~`-expanded, blanks dropped).

## TMPDIR Handling
`EvoGit.Sandbox.resolve_tmpdir/0` returns the managed per-task dir when `TaskTmpdir.current/0` has one (no `Platform.tmp_paths` check), else the legacy constant resolution (`$TMPDIR` only when it exists and is under a system tmp path).
All backends export it as `TMPDIR` and grant it read+write IN ADDITION to the always-writable system tmp dirs (`/tmp`, `/var/tmp`); the disabled/None paths export it via `Helpers.temp_env_vars/0` with no isolation.
Runtime temp files land under `resolve_tmpdir/0` (`genesis_partial_outputs/`, skill scripts, git `-F` message files); cleanup is best-effort with NO runtime-wide sweep.

## VCT Workspace Run — the ONE canonical sandbox fact carrier
A process carrying a non-empty `Process.get(:workspace_members)` — the `[%{id, path, worktree}]` list, member order — is a WRITABLE multi-repo run. That key IS the carrier: `EvoGit.Agent.Session.Setup` installs it in the session/worker process and `EvoGit.ToolRuntime.Executor.install_workspace_role/1` re-installs the IDENTICAL shape inside every spawned tool task (a spawned task starts with an EMPTY process dictionary), rebuilt from the request role's `:member_worktrees` map plus the workspace map's member `"path"`.
The run's cwd is `workspaces/<slug>` INSIDE the agent's own git worktree of the VCT root repository (`<vct root>/.genesis/workers/worker_T<n>_A<m>/workspaces/<slug>`), holding one directory symlink per member id plus the workspace's own `CONTEXT.md` (a regular file tracked by the VCT repository).
`workspace_spec_opts/0` therefore yields the same grant for a foreground shell, a `run_with_partial/7` background read and a skill script:
- `write_roots` = every member worktree path (member order) THEN the workspace directory itself, deduped — no real repository working tree and never the VCT root repository;
- `git_metadata_dir` = every member worktree's metadata dir (`Helpers.git_metadata_dir(worktree, member_repo_root)`, so a `gitdir:` pointer yields the COMMON dir) PLUS the VCT ROOT repository's metadata dir (`<vct root>/.git`) — the workspace's own CONTEXT.md commit runs `git` from the workspace directory inside that worktree, so the VCT repository must stay writable while the rest of the VCT tree and `data_dir` stay denied; the root is derived from `Process.get(:vct_root)`, then the worktree root implied by `Process.get(:workspace_context_root)` (`<root>/.genesis/workers/…`), then `EvoGit.VCT.root_dir/0`, accepted only when it is a real directory;
- `workspace_write_paths` = `[<workspace dir>]` (always present, `[]` when unknown) so macOS narrows its genesis grant to this run's own CONTEXT.md anchor.
A caller-supplied `:write_roots`/`:git_metadata_dir` is REPLACED, `read_only_cwd` is NOT forced and every other key (`:execution_id`) is preserved; an ordinary process's opts list and log output stay byte-identical.
On `EvoGit.Sandbox.None` the same dispatch point emits the once-per-BEAM `warn_read_only_cwd/0` line: the member worktrees and the workspace directory inside the run's VCT-root worktree are writable but protected only by the tool layer.

## Rendering & kill primitives
- Linux `args/5` and `detached_args/6` delegate to ONE private `build_args/6`; the `ReadWritePaths` group is `spec.write_roots ++ spec.tmp_paths ++ spec.cache_write_paths ++ spec.nix_paths ++ task_tmpdir ++ spec.git_metadata_dirs`, so a read-only cwd emits no writable entry while `WorkingDirectory=<cwd>` stays.
- bwrap `args/5` → `build_args/4`: `["--die-with-parent","--new-session"] ++ unshare_flags ++ ro-bind/--dev/--proc ++ tmp_binds ++ write_binds ++ task_tmp_binds ++ deny_tmpfs ++ ["--chdir", cwd] ++ env ++ ["--", cmd | args]`.
- macOS `run/4` spawns `sandbox-exec -p <profile> -- <cmd>`; `run_with_partial/7` uses `Helpers.run_tracked_command/7`; both attach a `:posix` handle.
- None: `System.cmd` on POSIX; Windows uses a directly owned `Port.open({:spawn_executable, …})`.
- Timeout kills the whole child tree (`Helpers.kill_process_tree/1`: TERM → 100 ms → KILL, `:kill_grace_ms` a call-time test seam); a Linux timeout stops the unit asynchronously through `SandboxProcessRegistry.release/1`.

## macOS SBPL Profile
`generate_profile/3` emits `(version 1)` + `(deny default)`, READS allow-by-default at the ROOT (`(allow file-read* (subpath "/"))`) and deny-by-default WRITES with an explicit allow list; SBPL deny rules beat allows, so the credential deny-read list is what protects sensitive stores.
Groups, in order: root read allow; a cwd read allow (only when the cwd is not a write root); nix read+write when enabled; read+write pairs for `write_roots` and `git_metadata_dirs` (per SPELLING — Seatbelt matches resolved vnodes, so `/tmp` → `/private/tmp` needs both); tmp paths + managed per-task tmpdir; the genesis (config/data) group — `[config_dir, data_dir]` for an ordinary spec, `spec.workspace_write_paths` for a workspace spec; home read allow; the credential deny-read list (with macOS-only `Library/Keychains`) + system-level denies in both spellings; `read_only_subpaths` (`~/.ssh/known_hosts`, `~/.ssh/config`); host `$TMPDIR` read; `file-read-metadata`; cache writes + `/dev/null`/`/dev/dtracehelper` + deny-write credentials; ONE `(deny system-fcntl (fcntl-command 80 110))`; `(limit number <max_processes>)` + process-exec/fork; `(allow network*)` (deliberate); mach/sysctl/ipc baseline allows.

### Unverified-rule fail-safe — do not remove
The `(limit …)` syntax and the `system-fcntl` deny could not be validated without a macOS host, and a rejected rule makes `sandbox-exec` refuse the WHOLE profile.
`strip_unverified_rules/1` is the ONE transformation that drops both; `run/4`/`run_with_partial/6` retry ONCE with the stripped profile, then cache `true` at `{EvoGit.Sandbox.MacOS, :process_limit_rejected}` and warn once.

## macOS Git Commit Coverage
A linked worktree's `.git` is a `gitdir:` FILE; `Helpers.git_metadata_dir/2` reduces it to the repository's COMMON dir only when the pointer's immediate parent is named `worktrees`, so objects/refs/index are covered.
`commit.gpgsign = true` breaks sandboxed commits by design (`~/.gnupg` is deny-read).

## Windows / None Backend
No OS-level isolation, no resource limits, no network isolation; the ONE hardening is the timeout's whole-tree kill.
`Port.open` on OTP 29 must not receive a charlist-only `:env`; `:os.find_executable/1` raises on a BINARY (use `System.find_executable/1`, plus known-location fallbacks for powershell/pwsh); `Port.info(:os_pid)` can be `:undefined` (normalized to `nil`, degraded stats); legacy `["-Command", cmd]` PowerShell invocations are transformed to `-EncodedCommand`; `Port.open` does no PATH search, so bwrap resolves to an absolute path first.

## Constraints
- Shared helpers live in `EvoGit.Sandbox.Helpers` — the anti-duplication home; new cross-backend helpers belong there.
- `shell_escape/1` is security-sensitive (command-injection prevention) — exactly one definition.
- `kill_process_tree/1` is total and expects a session/process-group leader (`bwrap --new-session` and the `wait_for_os_pid/2` spawn shapes both give one).
- Two default-inert, call-time test seams: `:evo_git, :sandbox_backend_override` (an atom module) and `:evo_git, :sandbox_mode_override` (`:auto | :enabled | :disabled`); neither is a user-facing switch. NO app-env sandbox switch exists — `config :evo_git, sandbox: :auto` is unread; mode/backend resolve only through `EvoGit.Config.resolve([:sandbox, :mode|:backend])`.
- Under `:test` every Linux backend is gated (`@mix_env == :test`), so tests exercise the disabled `bash -c` path and assert the built `%Spec{}`/argv instead of real mounts.

## Known Issues / Test Strategy
- `spec_test.exs` is the only `async: true` sandbox module (it drives `Spec.build/2` through injection seams only); `workspace_spec_test.exs` and `tool_runtime_test.exs` are `async: false` because they pin the call-time seams and the once-per-BEAM latches.
- Pinned: `Linux.args/4`, `Bwrap.args/4` and `MacOS.generate_profile/3` reproduce the documented rule groups (credential list/order, tmp/cache/nix/git-metadata pairs, the macOS limit + fcntl lines); the read-only posture (`write_roots: []`/`read_only_cwd: true`, `git_metadata_dir: nil`) removes only the write grants.
- Pinned: the workspace grant (both member worktrees, the workspace directory `workspaces/<slug>` as a write root, both member git dirs, the VCT root git dir, `workspace_write_paths`) is identical when built in a TOOL TASK through `ToolRuntime.Executor`'s install path and when built in the session process; an ordinary spec renders byte-identically; `None` emits its one-shot notice for a workspace spec.
- `Nix.active?/0` has no platform gate but neither Windows path consults it — Windows runs without the dev-env `source` every Unix backend performs.
- Still needs a real-Mac check: the `(limit …)`/`system-fcntl` forms (mitigated by the fail-safe retry) and the SSH-literal-vs-deny-precedence interaction.
