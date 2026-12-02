# EvoGit — Root

## Intent

EvoGit is an evolutionary software development framework built in Elixir.
It models a codebase as a hierarchical **Context Tree** (Spatial Dimension) and evolves it through a DAG of Git commits (Temporal Dimension); AI agents recursively build and optimize software, guided by spatial contracts in per-directory CONTEXT.md files.
This is an **Elixir umbrella project** with two child applications:

| App | Directory | Purpose |
|-----|-----------|---------|
| `:evo_git` | `./apps/evo_git/` | Core runtime — agent execution, Git interactions |
| `:evo_dash` | `./apps/evo_dash/` | Phoenix LiveView dashboard — real-time visualization and task management |

The full design specification is documented across the CONTEXT.md tree.

## Context scopes — Shared above the divider, Local below it

Every CONTEXT.md holds two scopes split by ONE divider line: a single HTML comment on a line of its own, marking where the Local scope begins.
Everything ABOVE it is **Shared** — inherited by this node AND all of its descendants, so every agent in the subtree gets it in its prompt.
Everything BELOW it is **Local** — it loads only for agents assigned to this directory.
A file with no divider is entirely Shared, and headings stay free-form in both scopes.
The exact marker text and the full convention are specified in `docs/context-scopes.md`, the authoritative spec for the two scopes.

## Routing Table

One line per direct child area; the child's own CONTEXT.md is the contract for that subtree.

- `./apps/evo_git/` → Core runtime (agents, scheduler, git adapter, runtime phases) — `apps/evo_git/CONTEXT.md`
- `./apps/evo_dash/` → Phoenix LiveView dashboard (project workbench, agent inspector, tasks/review surfaces) — `apps/evo_dash/CONTEXT.md`
- `./docs/` → Long-form design records & reference documentation; holds `docs/context-scopes.md`, the authoritative spec for the Shared/Local divider — `docs/CONTEXT.md`
- `./config/` → Environment-based Elixir configuration — `config/CONTEXT.md`
- `./rel/` → Mix release templates + `rel/overlays/bin/genesis`, the `genesis_server` CLI (serve/start/stop/status/logs, connect, remote, update) — `rel/CONTEXT.md`
- `./scripts/` → Headless-server installer `install.sh` and its smoke test — `scripts/CONTEXT.md`
- `./desktop/` → Tauri desktop shell (native WebView wrapper, sidecar lifecycle management, custom title bar with NATIVE OS chrome as the default: the window goes frameless on Windows/Linux only when the dashboard's `#desktop-titlebar` strip explicitly invokes `set_custom_titlebar {active: true}` after its hook owns drag/double-click/maximize and has bound its controls, native chrome returns on every navigation start and on `{active: false}`, and macOS keeps its permanent overlay title bar with native traffic lights — so a missing or stale dashboard strip leaves a fully usable native title bar instead of an unclosable window) — `desktop/CONTEXT.md`
- `./nix/` → NixOS build support (vendor bundling helper for local desktop builds) — `nix/CONTEXT.md`
- `./.github/workflows/` → CI/CD pipelines (desktop app build on release; publishes `genesis_server_*.tar.xz` + `.sha256`, `install.sh` and `latest.json`) — `.github/workflows/CONTEXT.md`

The long-form routing map behind this table (one bullet per subsystem contract, each naming the implementing modules) is in `docs/routing-map.md`, while the root-only release/tooling procedures (`mix bump.version`, `mix changelog`, `mix store.maintenance`, `mix migrate.store`, native binary bundling, the I/O benchmark).

## Constraints

- Umbrella structure: all deps, build artifacts, lockfile at root (`./deps/`, `./_build/`, `mix.lock`)
- Elixir ~> 1.18 required
- Git CLI only — no libgit2 bindings
- No source code at root — all code under `./apps/`
- Agents commit before delegating subagents (auto-commit fallback enforced)
- Genesis stores its runtime artifacts (agent worktrees, state) under a `.genesis/` directory at each repo root; that directory must be git-ignored everywhere (root `.gitignore` and the `.gitignore` Genesis auto-writes into new repos)
- LLM-generated code runs under platform-appropriate sandboxing (systemd-run on Linux, bwrap/bubblewrap on Linux without systemd, sandbox-exec on macOS, direct on Windows — Windows currently has NO sandbox), with backend preference `[sandbox] backend = "auto" | "systemd" | "bwrap"` (`auto` tries systemd-run first, then bwrap, then no sandbox); no code may assume a working sandbox backend, and the per-host probe behaviour, the current macOS profile and the target design are in the Local section (§Sandbox policy detail).
- No hardcoded model or username — users configure via `~/.config/genesis/config.toml`
- SQLite stack (`xqlite` + its Ecto adapter) moves as ONE unit: `{:xqlite, "~> 0.16.0"}` in `apps/evo_git/mix.exs` paired with the `xqlite_ecto3` git `ref:` pin (each adapter revision requires exactly one xqlite minor series — `~> 0.16.0` since ref `8f2e632`), because a bulk `mix deps.update --all` that moves only one of them fails resolution or ships a half-migrated driver.
- Dependency security floors — `mix hex.audit` must stay clean: every prod-visible floor stays pinned by the explicit dep in the owning `apps/*/mix.exs` (or by the committed `mix.lock` for a purely transitive package), a floor is never lowered, and any `mix deps.update` of the LLM, dashboard or phoenix stack is re-verified against the per-CVE list in the Local section (§Dependency security floors).
- Any `mix.lock` change — or any change to the PROD-VISIBLE dependency set in a `mix.exs`, e.g. moving a dep out of `only: [:dev, :test]` — requires recomputing the `mixFodDeps.hash` in `genesis.nix` as described in the Local section (§Dependency security floors).
- User config follows XDG conventions

## Architecture Summary

EvoGit has two OTP applications under an umbrella:

- **`:evo_git`** (Core Runtime): AgentScheduler GenServer managing worktree pools, LLM/tool slot management with global backoff, agent implementations, Git adapter, and two-phase execution (Genesis → Evolution); 3-level configuration (built-in defaults → user TOML config → session-level runtime overrides).
- **`:evo_dash`** (Web Dashboard): Phoenix LiveView interface with project-based task management, agent tree inspector, runtime settings panel and an in-browser config editor (Bandit, Tailwind CSS 4 + DaisyUI, SQLite via Ecto / `xqlite_ecto3`).

Key design: spatial context tree for routing, phylogenetic graph for temporal evolution, transient agents in isolated worktrees, multi-repo support via absolute path resolution, slot-based concurrency with LLM rate-limit backoff, multi-platform sandboxing, and a dynamic skills system.

## Development Notes

- `mix precommit` — format code and run tests before committing
- **Umbrella-aware formatting** — the root `.formatter.exs` declares `subdirectories: ["apps/*"]` with `inputs` covering only root-level files; each app carries its own `.formatter.exs` (`apps/evo_dash` with `import_deps: [:phoenix]` + `plugins: [Phoenix.LiveView.HTMLFormatter]` covering `.heex` and `~H`, `apps/evo_git` a plain default), so `mix format` / the CI gate `mix format --check-formatted` from the root cover the whole umbrella.
- `mix test` — execute the test suite
- `mix deps.get` — fetch dependencies
- `mix compile` — compile and check for errors

<!-- genesis:local -->

## Sandbox policy detail

- LLM-generated code runs under platform-appropriate sandboxing (systemd-run on Linux, bwrap/bubblewrap on Linux without systemd — e.g. Docker — filesystem isolation only, sandbox-exec on macOS, direct on Windows); backend preference via `[sandbox] backend = "auto" | "systemd" | "bwrap"` (`auto` tries systemd-run first, then bwrap, then no sandbox). The bwrap backend runtime-probes its environment (`EvoGit.Sandbox.Bwrap.capability/0`; override via app env `:bwrap_capability`): in rootless podman containers (container root without CAP_SYS_ADMIN) it runs `:degraded` — `--unshare-pid` dropped (the kernel blocks fresh-procfs-in-nested-pid-ns), filesystem isolation retained; an environment where even the degraded shape fails is `:unusable` and `:auto` falls back to no sandbox. **Windows currently has NO sandbox** (`EvoGit.Sandbox.None`, `enabled?/0` hardcoded `false`, direct `System.cmd`), and the macOS profile is allow-most-read with plain string-interpolated paths; the policy itself lives ONCE in `EvoGit.Sandbox.Spec.build/2`, the spec every Unix renderer consumes, and `EvoGit.Sandbox.backend_reason/0` plus the once-per-BEAM `warn_if_unisolated/0` make a no-isolation host (Windows) visible instead of silent; the target design — one `EvoGit.Sandbox.Spec` consumed by per-OS renderers, a small standalone Rust helper (`genesis-sandbox.exe` → Windows **MXC**/PSEC, modelled on OpenAI Codex) and a hardened Seatbelt profile built from `-D` parameters with writable-root/ancestor anchors — plus its P0–P4 plan, non-goals, gotchas and test strategy live in `./docs/platform-sandbox.md` (read it before adding a backend or changing the policy spec; resource governance/OOM is a separate workstream there). Details: `apps/evo_git/lib/evo_git/sandbox/CONTEXT.md`

## xqlite 0.16 semantics

  xqlite 0.16 semantics the core code and docs are written against: a call that meets another connection's lock answers at once and waits IN THE CALLING PROCESS (no VM thread held; raw `XqliteNIF` calls never wait — `Xqlite.retry_busy/3` is the wrapper), the busy error is `{:database_busy, %{code, message, retry, retries, elapsed_ms}}` / `{:database_locked, %{code, message}}` (adapter `%XqliteEcto3.Error{type: :database_busy | :database_locked}`), and `PRAGMA busy_timeout` read through SQL answers `0` — `Xqlite.get_busy_timeout/1` reads the configured wait.
  Details: `apps/evo_git/lib/evo_git/store/CONTEXT.md` + `apps/evo_git/lib/evo_git/repo.ex`.

## Dependency security floors — per-dependency detail

- Dependency security floors — `mix hex.audit` must stay clean.
  `req_llm >= 1.30.0` (EEF-CVE-2026-107685) is pinned by the explicit `{:req_llm, "~> 1.30"}` dep in `apps/evo_git/mix.exs`, `bandit >= 1.14.1` (the HTTP/2 flow-control, HPACK/header-list, chunked-body and WebSocket-close advisory batch EEF-CVE-2026-108525 … 115269, plus EEF-CVE-2026-116078 — HTTP/2 1-byte DATA frame memory amplification) is pinned by the explicit `{:bandit, "~> 1.15.0"}` dep in `apps/evo_dash/mix.exs`.
  `phoenix >= 1.8.17` (EEF-CVE-2026-128361 — an unsanitized presence key crashes the Presence tracker; EEF-CVE-2026-129344 — a client-selected V1 serializer crashes shared broadcast dispatch on binary payloads) is pinned by the explicit `{:phoenix, "~> 1.8.17"}` dep in `apps/evo_dash/mix.exs`.
  `phoenix_live_view >= 1.2.14` (EEF-CVE-2026-126334 — joining a LiveView without `"url"` skips its `live_session` `on_mount` hooks) is pinned by the explicit `{:phoenix_live_view, "~> 1.2.14"}` dep in `apps/evo_dash/mix.exs`.
  `db_connection >= 2.10.3` (EEF-CVE-2026-133555 — code execution through the `:log` option of forged `DBConnection.Stream`/`PrepareStream` structs when a downstream component decodes untrusted terms) is pinned by the explicit `{:db_connection, "~> 2.10.3"}` dep in `apps/evo_git/mix.exs`, whose floor only lifts `ecto_sql` 3.14's own `~> 2.9` requirement.
  `mdex >= 0.15.0` (the MDEx CPU-denial-of-service batch — EEF-CVE-2026-131906 cubic nested block-quote rendering, EEF-CVE-2026-135775 trailing-parenthesis rescan, EEF-CVE-2026-129522 auto-close link rescan, EEF-CVE-2026-137162 block-quote prefix expansion, EEF-CVE-2026-134915 HTML tag tracking, EEF-CVE-2026-134916 Quill Delta nested quotes; 0.14.9 is still affected) is pinned by the explicit `{:mdex, "~> 0.15.0"}` dep in `apps/evo_dash/mix.exs`.
  `phoenix_html >= 4.4.0` (EEF-CVE-2026-117645 — attribute-name injection in `attributes_escape/1`) is pinned by the explicit `{:phoenix_html, "~> 4.4"}` dep in `apps/evo_dash/mix.exs`, `jsv >= 0.26.2` (EEF-CVE-2026-117680 — regex match-budget exhaustion treated as a non-match, bypassing `patternProperties`; jsv is transitive via `req_llm`'s `>= 0.26.2 and < 1.0.0-0`) is pinned by the explicit `{:jsv, ">= 0.26.2 and < 1.0.0"}` dep in `apps/evo_git/mix.exs`, `ecto >= 3.14.3` (EEF-CVE-2026-118391 — unbounded query cache growth from interpolated JSON paths and splice lists) is only guaranteed by the committed `mix.lock` (reached through `xqlite_ecto3`'s `ecto_sql` plus the explicit `{:ecto, "~> 3.14"}` dep in `apps/evo_git/mix.exs`, whose `~> 3.14` range admits the patch — re-check after any `mix deps.update` of that stack), while `plug >= 1.20.4` (EEF-CVE-2026-120287 — multipart part and header framing not charged against the `Plug.Parsers.MULTIPART` `:length` limit) is only guaranteed by the committed `mix.lock` (transitive via phoenix/bandit — re-check after any `mix deps.update` of that stack), `plug_crypto >= 2.2.1` (EEF-CVE-2026-105963) is only guaranteed by the committed `mix.lock` (purely transitive via phoenix/plug — re-check after any `mix deps.update` of that stack); any `mix.lock` change — and any change to the PROD-VISIBLE dependency set in a `mix.exs`, e.g. moving a dep out of `only: [:dev, :test]`, which changes the `mix deps.get --only prod` output with `mix.lock` untouched — requires recomputing the `mixFodDeps.hash` in `genesis.nix` (set `lib.fakeHash`, build, copy the reported hash, and `nix build --rebuild` if a silently reused stale FOD is suspected — `precompiled_nifs` hashes move only when a pinned NIF package version changes)

## Detailed Routing Table

The long-form routing map — one bullet per subsystem contract, each naming the implementing modules and the owning child `CONTEXT.md` — is in `docs/routing-map.md` (indexed in `docs/CONTEXT.md`).
The Shared routing table above remains the delegation entry point, and each child `CONTEXT.md` is authoritative for its subtree.
## API Surface

### Top-Level Files

| File | Purpose |
|------|---------|
| `mix.exs` | Umbrella Mix project — apps_path, three releases: `genesis` (both apps), `genesis_desktop` (standard mix release with `include_erts`, bundled as a Tauri resource), `genesis_server` (headless server for non-desktop hosts AND the SSH remote-dev target — ONE instance per host serves plain HTTP plus runtime-toggled distribution: both apps, `include_erts`, no `wx`). Reads the version from `VERSION`. |
| `VERSION` | Single source of truth for the project version; all umbrella `mix.exs` files read it, the desktop manifests are synced by `mix bump.version`. |
| `flake.nix` | Nix flake — `devShells.default` (Erlang/OTP 29, Elixir 1.20, Rust, Tauri v2 native deps), `packages.default` via `genesis.nix` (`nix build`), `apps.default` (`nix run`). |
| `genesis.nix` | Nix derivation — builds the Genesis Mix release with `beamPackages.mixRelease`, pre-fetched Rustler NIFs and vendored ripgrep/git. |
| `genesis-desktop.nix` | Nix derivation — builds the `genesis_desktop` Mix release, then the Tauri Rust binary via `rustPlatform.buildRustPackage`, wrapped together; `packages.desktop`. |
| `README.md` | User-facing documentation: installation, model configuration, architecture overview |
| `.formatter.exs` | Code format configuration (umbrella-aware; see Development Notes) |
| `LICENSE` | Project license |

### Task data plane

Objectives are submitted and observed through the dashboard task form, the Genesis Assistant, and the MCP endpoint (`docs/agent-mcp.md`).
Every path — `NodeContext.start_task` (dashboard) through `EvoGit.TaskRegistry.start_task/2` → TaskExecutor → runtime phases — uses the same data-plane key contract: `:path` is absolute before enqueue, `:mode` is a STRING, and `RuntimeOpts` raises on atoms.
Task-level options are `path`, `mode`, `starting_commit` (evolve), `node_path` (workspace-relative for a workspace run), `archive`, `attachments` (the root agent's first message), `session_mode` (`"oneshot"`/`"interactive"`) and `persistent_state` (boolean, absent → `true`; `false` disables durable agent-state checkpoints for that task), plus the DERIVED `:vct_point` and `:workspace`/`:workspace_point` facts (ordered members included) that admission sets when `:path` is a `vct:///…` point; the retired `:foreign_repos` opt no longer exists (a stored value is inert), and objectives come from the task form or MCP, not a prompt file.
Custom-agent mode is the option pair `mode: "custom"` plus `:agent` (custom agent id).
Canonical selection is `provider_profile_id` + `model` + optional `reasoning_effort`, validated with the schema and enqueued as `model_spec: spec, model_id_locked: true`; Auto omits both keys.
Canonical nonempty `llm.providers` takes precedence over legacy `llm.models` / flat config; old model profiles normalize one-for-one into separate accounts.
Configured defaults are `[llm] default_provider_profile` (else first account), account `default_model` (else first nested model), then model-over-account reasoning defaults; effort-list order never implies a default.
Config is persistent in config.toml and is never changed by task submission.
`EvoGit.CommandShell` is only the `run_command` agent tool's literal command registry.
Details: `apps/evo_git/CONTEXT.md` + `apps/evo_git/lib/evo_git/CONTEXT.md`.

### Custom Agents & Custom Task Mode

Users define custom agents declaratively in `<config_dir>/agents.toml` (pure TOML: `name`, `description`, `prompt` system prompt, `agent_type` read/read_write, `delegation_level`, `model_id`, `max_turns`, `tools`, `subagents`; ids auto-derived from slugified names).
An optional `[model_selection] script` is a short user Elixir body evaluated per agent spawn (an `agent` map in scope: `agent_type`, `custom_agent_id`, `depth`, `parent_id`, `task_id`, `objective`; last expression = provider-profile/account id selecting its defaults, `nil`/`""`/`false` → default) via `EvoGit.CustomAgents` / `EvoGit.Agents.Custom` / `EvoGit.CustomAgents.ModelSelector` (compile-once stat-validated cache, never raises user-code errors).
Custom-agent `model_id` remains the legacy-named account-ID default, distinct from a task's concrete `model_spec`.
Model priority per spawn: explicit canonical task selection (including inherited locked selection) → locked legacy ID → script → canonical definition/inherited `default_model_spec` → legacy spec/custom-definition ID → configured default.
A locked canonical selection propagates the entire account/model/effort identity to children and overrides child choices; invalid canonical selections fail closed, while unknown legacy script IDs retain configured-default fallback.

**Custom tools** — users add LLM-callable tools by dropping Elixir source (`.ex`/`.exs`) or compiled BEAM (`.beam`) into `<config_dir>/tools/`: each file implements the `EvoGit.CustomTools.Tool` behaviour (`schema/0`, `execute/2`, optional `read_only?/0` defaulting to `false` → WRITE).
They load lazily + cached by file fingerprint, are opt-in via a custom agent's `tools` whitelist (an absent `tools` yields only the built-in set), and dispatch through the SAME tool-dispatch + write-gating path as built-ins; dashboard Settings → Agents shows a "Custom Tools" panel alongside the custom-agents list editor + model-selection script editor.
Detail: `apps/evo_git/lib/evo_git/custom_tools/CONTEXT.md` + `apps/evo_git/lib/evo_git/custom_agents/CONTEXT.md` + `apps/evo_dash/CONTEXT.md`.

**Custom task mode** (entry point for custom root agents): a 4th dashboard task mode **"Custom Agent"** (combined-mode string `"custom_agent"`) maps to `{:evolve, mode: "custom", agent: <custom_agent_id>}` — task type stays `:evolve`, mode opt value `"custom"` (a STRING from every entry point; RuntimeOpts normalizes); `EvoGit.Runtime.Evolution.run/2` routes `"custom"` to a custom-root path with evolve semantics (reviewable `merge_and_report`), and a missing/empty `:agent` raises a descriptive ArgumentError before any repo I/O.
Custom task mode is the dashboard's **"Custom Agent"** mode or the MCP equivalent (mode `"custom"` plus a root agent select); custom agents are root-only this version (not spawnable as subagents), `delegation_level` default `:low`; the task form has an Agent select plus provider/model/reasoning selection with an explicit "Auto (by rules)" provider option.
Details: `apps/evo_git/CONTEXT.md` + `apps/evo_dash/CONTEXT.md`.

## Root-only procedures & policies

- `mix bump.version <new-version>` — bump the version from `VERSION` and sync it to the Tauri/Cargo desktop manifests in one step
- `mix store.maintenance [--data-dir <path>] [--vacuum]` — task-store upkeep: `PRAGMA optimize`, and `--vacuum` to reclaim freed pages (`VACUUM`, switches `auto_vacuum` to incremental); never runs automatically
- `mix migrate.store` — report/apply task-store Ecto migrations manually (normally a no-op; boot applies them)

### Platform-Specific Native Binaries (vendored tools, release bundling)

Only two platform binaries are vendored today — `rg` (all platforms) and `git` (Linux `git`; Windows MinGit at `windows-x64/mingit/cmd/git.exe`; macOS uses Apple git from PATH).
They are NEVER committed: CI and Nix drop them into `apps/evo_git/priv/vendor/{linux-x86_64,linux-arm64,macos-arm64,macos-x86_64,windows-x64}/` before `mix release`, and `EvoGit.Executable.resolve/1` resolves PATH first with the bundled copy as fallback (`Application.app_dir(:evo_git, "priv/vendor/<platform>")`, `:code.priv_dir` fallback; dev `_build` priv is a symlink to `apps/evo_git/priv`), degrading to the bare name when the platform dir is absent.
Mix releases copy `priv/` automatically, so a binary present before `mix release` lands in the desktop `resources/genesis-backend` tree AND both `genesis_server_*.tar.xz` tarballs with no extra staging; `rel/overlays/bin/` is `genesis_server`-only (`overlays:` is declared on that release alone), and `tauri.conf.json` declares no `externalBin` sidecar — only the `resources/genesis-backend` release directory.
No Elixir code compiles native code (no `cargo`/`rustc`/`cc`/`make` invocation in `apps/` — `mix bump.version` rewrites `Cargo.toml`/`Cargo.lock` as text): the only Rust crate is `desktop/src-tauri` (standalone, no root Cargo workspace), built by `tauri build` in CI and by `rustPlatform.buildRustPackage` + `cargoLock.lockFile` in `genesis-desktop.nix`.
Adding a new binary therefore touches: `EvoGit.Executable` (name/platform mapping), a per-platform CI "Bundle vendor binaries" step (+ sha256 pins, and `Set up Rust` must move/be added before the release build), `genesis.nix` `postInstall`, `nix/bundle-vendor.sh`, a `.gitignore` entry — and on macOS `desktop/scripts/sign-macos-nested.sh` signs EVERY Mach-O under the copied release tree automatically (the `genesis_server` tarballs are neither signed nor notarized, and Windows has no Authenticode at all).
Details: `./nix/CONTEXT.md` ("Rust Binaries & New Native Payloads"), `./.github/workflows/CONTEXT.md` ("Native (Rust) binaries beyond `tauri build`"), `./rel/CONTEXT.md`, `./apps/evo_git/` CONTEXT.md → "Executable Resolution".
### I/O Benchmark (`mix bench.io`)

A self-contained tool for comparing machines, filesystems and SSDs — NOT part of the test suite.
It seeds a throwaway synthetic git repo and measures per-cycle worktree create, random reads/writes, `git status`/`add`/`commit`, reclaim and prune/branch-delete in the real `WorktreeManager` order, reporting cycle time, cycles/s and a mean/median/p95/min/max breakdown with per-phase share and throughput; `--json` emits a machine-readable result.
Key flags: `--dir PATH`, `--iterations`, `--warmup`, `--files`, `--writes`, `--reads`, `--file-size`, `--fsync`, `--seed`, `--label`, `--keep`; no Genesis runtime boots, and a run is disposable unless `--keep`.
Detail: `apps/evo_git/lib/evo_git/bench/CONTEXT.md`.
### Test Runtime & Parallelism Policy

Code integrity matters, and so does the test suite's runtime: a slow suite taxes every future change, so **test speed is part of test quality and an unnecessary `async: false` module is a defect**, not a style choice.
ExUnit runs ALL `async: true` modules concurrently and THEN drains the `async: false` ones one at a time — so only work removed from that serial tail, or made cheaper, shortens a suite.
**New tests default to `async: true`.** A module may be `async: false` only when it mutates BEAM-global state another concurrently running module can observe (a process-wide env var, an app-env key, `:persistent_term`, a global ETS table or singleton GenServer, a shared PubSub topic it asserts on), and it then carries an in-file comment naming the exact forcing global; the suite's `test/CONTEXT.md` lists the sync modules and their reasons.
**ExUnit parallelises across MODULES, never within one** — splitting an oversized suite into several async modules is the lever.
Buy speed with the established patterns, never by weakening an assertion: default-inert call-time seams (`Application.get_env(:evo_git, key, production_default)` read at the call site; `EvoGit.Platform.config_dir/1`'s `:config_dir_fun`), per-process overrides resolved via `Process.get`/`$callers`, uniquely-named isolated Store/TaskRegistry instances instead of the app-global pair, and event-driven/bounded-poll waits instead of fixed `Process.sleep`; removing a redundant or over-blocking test is allowed when it buys real parallelization and a fixture may be simplified for speed, but a surviving assertion keeps its full strength and the documented "pins that must not be weakened" stay pinned.
Judge a change by the TOTAL wall clock of the app's suite, not by the sync figure alone (a sync→async move that shifts work into an already-saturated async cohort is a regression and gets reverted); the host is shared, so absolute timings swing several-fold under load — compare a same-session A/B and repeat runs before concluding anything.
Per-suite rules, the measured cost profile and the remaining sync inventory: `apps/evo_git/test/CONTEXT.md` and `apps/evo_dash/test/CONTEXT.md`.
**Test VM node identity** — root `mix test` compiles and runs both apps in one VM, so tests must not start or stop distribution in that VM; core distribution and remote-connection smoke tests use bounded OTP peers instead.
### Internationalization (i18n) Development Policy

The web dashboard (`:evo_dash`) is internationalized with Gettext — all user-facing strings in LiveViews, components, helpers and templates are wrapped with `gettext/1,2`; the `:evo_git` core is deliberately NOT internationalized (English-only).
**During development, agents do NOT need to care about PO files or translations.**
- **Never** run `mix gettext.extract`, `mix gettext.merge`, or `mix translate` during feature work: POT/PO and translations are maintained centrally and updated once per release (`mix gettext.extract` → `mix gettext.merge` → `mix translate apps/evo_dash/priv/gettext/default.pot all`, AI-powered via `deepseek-v4-flash`).
- Just write `gettext`-wrapped strings; when a meaning needs anchoring for the release-time AI translator (ambiguous short labels, domain jargon), add a **Chinese comment** next to the `gettext` call — the ONLY i18n work expected during development.
- Full details: `apps/evo_dash/CONTEXT.md` → "Internationalization (i18n)".

### Versioning

The project version has a **single source of truth**: the root `VERSION` file.
The three umbrella `mix.exs` files read it dynamically via a shared `version/0` helper; the desktop manifests (`desktop/src-tauri/tauri.conf.json` and `Cargo.toml`) carry a literal copy that must stay in sync.

`mix bump.version 0.2.0` updates `VERSION`, `tauri.conf.json`, `Cargo.toml`, `Cargo.lock`, and `README.md` (shields.io badge), asks whether to commit the touched files (never `git add -A`), then offers to generate the changelog (delegating to `mix changelog`); the CLI also supports `--version` / `-v`.

**AI changelog generation** — `mix changelog <version> [--from <ref>] [--to <ref>] [--model <id>] [--file <path>]`: PR/merge-aware first-parent collection, docs-only suppression via the `__NO_USER_FACING_CHANGES__` marker, two-stage map-reduce summarization into a Keep-a-Changelog section, and `CHANGELOG.md` maintenance — a release-time tool, like `mix translate`; implemented by `Mix.Tasks.Changelog` (`apps/evo_git/lib/mix/tasks/changelog.ex`), full design detail: `apps/evo_git/lib/mix/tasks/CONTEXT.md`.

## Subsystem Overviews

The sections below are condensed summaries of major subsystems. Each carries routing pointers to the child CONTEXT.md file that holds the full detail.

### Runtime Data Directory (`tasks.sqlite`)

The SQLite task database lives in the platform data directory resolved by `EvoGit.Platform.data_dir/0` (`apps/evo_git/lib/evo_git/platform.ex`) — NOT via Tauri's `path_resolver`: macOS `~/Library/Application Support/genesis/tasks.sqlite`, Linux `$XDG_DATA_HOME/genesis/tasks.sqlite`, Windows `%APPDATA%\genesis\tasks.sqlite` (WAL mode, sidecars beside it).
`EvoGit.Application.start/2` passes it to `EvoGit.Store`; `EvoGit.TaskRegistry.init/1` mirrors the same resolution.
Overrides, highest → lowest: the app env `config :evo_git, :data_dir` (only `config/test.exs` sets it, so test isolation outranks file config) → the config.toml `[data] dir` key (absolute or `~`-relative; invalid → `Logger.warning` + fallback; boot-time only) → the platform default; an override relocates the WHOLE data dir coherently (sqlite + sidecars, `mix migrate.store`, logs, caches, `genesis-source`) while per-repo `.genesis/` artifacts stay repo-root-fixed.
Desktop logs are `<data_dir>/logs/backend.log` and `shell.log`; headless boots log to stdout (journald, or `<data_dir>/server.log` on launchd/pidfile backends).
Persistence runs on Ecto 3.x via `xqlite_ecto3` (`EvoGit.Repo`, dynamic-repo capable) and `EvoGit.Store.Boot.run_migrations/1` migrates `priv/repo/migrations/` BEFORE any read/write.
`EvoGit.Store` is a thin GenServer facade over `store/operations/` + `store/schemas/` + `store/types/`; reads use 6 WAL readers, writes serialize through `EvoGit.Store.Writer`, and every read runs on a failure-isolated offload worker answering its documented degraded value — a slow read can never kill `EvoGit.Store` or `EvoGit.TaskRegistry`.
A SECOND SQLite file, `<data_dir>/agent_state.sqlite`, holds durable per-run agent state (`EvoGit.AgentState`: its own unnamed dynamic repo, own migrations in `priv/agent_state_repo/migrations/`, WAL + `synchronous: normal`, one serialized writer, append-only compressed message chunks) so checkpoint churn never contends with task reads; it is pruned on retention (default 7 days) and cascaded from task deletion — detail: `apps/evo_git/lib/evo_git/agent_state/CONTEXT.md`.
Migrations 1–9 define the clean-install and tagged-release upgrade schema; intermediate development databases with reused migration identities require explicit offline repair rather than automatic schema reconciliation.
The guarded one-time repair for the inspected development database lives in `apps/evo_git/scripts/repair_inspected_store.py`, with backup, rehearsal and recovery instructions in that directory's README.
A shipped migration version is an immutable identity and must never be reused or renumbered; version `20260815000010` is retired and must not be reused.
Boot refuses interrupted preservation artifacts without modifying them; migration and recovery contracts live in `apps/evo_git/lib/evo_git/store/CONTEXT.md` and `apps/evo_git/priv/repo/migrations/CONTEXT.md`.
Details: `apps/evo_git/CONTEXT.md` + `apps/evo_git/lib/evo_git/store/CONTEXT.md` + `apps/evo_git/priv/repo/migrations/CONTEXT.md` + `config/CONTEXT.md`.
### Desktop Backend Port & Orphan Prevention (dynamic port)

The `genesis_desktop` backend port is **never fixed**: the Rust shell resolves it once at startup (`resolve_backend_port`) — an explicitly-set `PORT` is honored **only while that port is free** (bind probe), else a random free ephemeral port is picked, so a stale `PORT=9999` from a zombie cannot wedge the app; that port drives the sidecar env, readiness probe, watchdog URLs and WebView URL.
Shell-generated client URLs use the literal loopback IPv4 `127.0.0.1` (never `localhost`), because the endpoint binds IPv4 loopback only while macOS/Windows resolve `localhost` through `::1` first (the "browser works, Tauri window cannot connect" bug).
Boot and crash recovery share ONE latch-gated navigation driver (6 × 10s) on a dedicated bootstrap thread (not the Tauri `setup` hook); `dashboard_loaded` is set only by a genuine `PageLoadEvent::Finished` for the backend URL, and a Genesis loading page is held for the whole readiness wait (90s first boot, 30s per watchdog restart).
**Quit** (tray Quit / Cmd+Q) waits for dashboard confirmation only when the backend is healthy AND the dashboard is loaded; otherwise it kills and exits immediately.
**Orphan prevention (TCP lifetime pipe — zero polling)**: the shell binds `TcpListener` on `127.0.0.1:0` and passes `EVOGIT_LIFETIME_PORT`; `EvoDash.DesktopLifetime` blocks on `:gen_tcp.recv(sock, 0, :infinity)` and stops the BEAM only on a GENUINE peer close (`{:error, :closed}` → `System.stop(0)`), and the Rust hold thread likewise ends only on a real peer EOF — a spurious close would self-stop with exit 0, so both retry transient errors boundedly.
Port/navigation/latch diagnostics go to `<data_dir>/logs/shell.log`.
Details: `desktop/CONTEXT.md` + `desktop/src-tauri/CONTEXT.md` + `apps/evo_dash/CONTEXT.md`.
### Task Cancellation Model (graceful cancel vs force kill)

Task cancellation has **two distinct actions** (both node-aware via the RemoteNode RPC chain).
**Graceful cancel** — `EvoGit.TaskRegistry.cancel_task/1` (also RemoteAPI/RemoteNode/NodeContext) sets the task to **`:cancelling`** and sends each running agent session `{:cancel, :graceful}`, so the session enters `:cancelling`, appends a save-work user message through the pending-message transport and records the cancel flag in `EvoGit.AgentScheduler.ControlPlane` (never a whole-struct ETS read-modify-write); the wrapper is NOT killed — the phase finishes normally (3-turn grace budget), the final-status mapping force-persists **`:cancelled`** with result/usage preserved, and the task stays reviewable.
`:pending` cancels immediately; `:cancelling` is idempotent; new root spawns are blocked while cancelling; escalation via `force_kill_task/1` works from `:cancelling`.
**Force kill** — `TaskRegistry.force_kill_task/1` kills all agents, the in-flight exchange worker and the session, persisting **`:failed`** with result nil'd (from `:running` or `:cancelling`); `:cancelled` therefore means ONLY gracefully-cancelled tasks.
Dashboard UI: a visible **Cancel** button (`[:pending, :running, :awaiting_input]`, warning modal) and **force kill** in the card's three-dot dropdown (`[:running, :awaiting_input, :cancelling, :pausing, :paused]`); `:cancelling` renders amber (the busy family, like `:running`/`:pausing`), `:awaiting_input` violet, `:paused` its own blue info family, and all of them appear in sidebar active lists.
Details: `apps/evo_git/CONTEXT.md` + `apps/evo_dash/CONTEXT.md`.
### Task Pause & Resume (whole-tree snapshot → thaw)

A task-level pause is distinct from the scheduler-wide pause (`AgentScheduler.pause/0`, a throttle that grants no new slots): it FREEZES ONE named task into a durable, resumable snapshot and releases its worktree and slots.
`EvoGit.TaskRegistry.pause_task/1` → `:pausing` (persist then broadcast) → `AgentScheduler.begin_task_pause/1` opens ONE `EvoGit.AgentScheduler.TaskFreeze` over the live roster, sets a PAUSE flag per agent in `ControlPlane` (atomic, beside the cancel flag) and purges their queued slot requests; every agent freezes at its exact position — a turn boundary, or PARKED inside `spawn_sub_agents/2` while waiting on its subagent batch — after a bounded quiesce (`:task_pause_quiesce_ms`, 120 s) lets in-flight TOOL batches finish, with a per-agent forced freeze (10 s grace) for a wedged session.
A pause never completes a subagent call: nothing is merged, no `sub_agent_results` slot is filled and no "child finished" narration is emitted; the durable in-flight `pending_tool_batch` marker is PRESERVED as the snapshot of that position, and a frozen child row keeps `status: "running"` with its own `pause_commit`.
Before the session stops it reaps background jobs, creates a worktree checkpoint commit anchored under `refs/genesis/salvage/<branch>`, persists the sha per agent (`agent_states.pause_commit`), `AgentState.flush/1`es as a durability barrier, and delivers a paused outcome that is neither `%Result{}` nor an error: no `:finalizing`, no merge.
`pause_kind` is DERIVED by `EvoGit.TaskRegistry.Pause.pause_kind/1`: `:clean` only when every agent proved `clean_freeze: true`/`durable: true` inside the quiesce; `:dirty` for a forced freeze, an unprovable clean freeze or an unavailable durable row (the row is `:paused` either way, `finished_at` nil, lease cleared, result/usage/archive preserved); a late straggler result never resurrects a paused row.
**Dirty pause** — boot `init/1` reconciliation and the one-shot `:lease_sweep` map a `:running`/`:pausing` row to `:paused` + `pause_kind: :dirty` when the task is resumable (`persistent_state` on AND durable agent state exists), instead of today's `:lease_expired` → `:failed`; non-resumable rows keep the old behaviour.
`resume_task/1` accepts `:paused` only and re-enqueues the SAME task id (never a new one) with the persisted opts re-validated, `status: :running`, `pause_kind` cleared and usage accumulated; the dispatch ctx carries `restore_agent_state: true`, `resume_kind: :clean_pause | :dirty_pause`, and the checkpoint sha as the worktree base.
A **clean** resume restores every agent with NO repair and NO "files may be inconsistent" wording (`resume_kind: :clean_pause`, one neutral resume notice); a **dirty** resume runs the crash repair plus exactly one `[RESUME]` notice (`resume_kind: :dirty_pause`), passing an explicit `pause_commit: nil` so a stale sha is never used.
Resumability is gated on the durable ROOT row and `EvoGit.AgentState.Snapshot` restores the WHOLE frozen tree under the same agent ids and topology: a `done` child contributes its stored result, a `running` child is re-spawned with its own conversation/worktree/`pause_commit` and continues its run, a child frozen before it registered becomes a `:fresh` spawn from the original call's spec, and a parent parked on its batch is rebuilt (never re-issued) and merges only when a child genuinely returns a result.
Interactive sessions and `persistent_state: false` tasks are refused (`:not_pausable`/`:not_resumable`) — a pause that cannot be resumed is never pretended; cancel wins over a pause, a pause during `:cancelling` is ignored, and `:paused`/`:pausing` tasks are force-killable.
Dashboard: **Pause** (`[:running, :pausing]` of a non-interactive run, confirm modal, disabled/"Pausing…" while the tree freezes) and **Resume** (`:paused`, one click for a clean pause, a warning-styled confirm for a dirty one), plus a card explainer strip that states the clean/dirty difference and that resuming thaws every agent (a parent still waiting on its subagents stays waiting); both actions run off-process with a per-task busy flag.
The same two actions are available to operators outside the dashboard: `EvoGit.TaskControl.pause/1`/`resume/1`, the MCP tools `genesis_pause_task`/`genesis_resume_task`, and `EvoGit.TaskRegistry.pause_task/1`/`resume_task/1` in the Assistant's `elixir_eval` write tier.
`:pausing` is busy (sidebar, `/server/status`, update gate/wind-down) while `:paused` is not busy but still sidebar-live, and neither is deletable by "clear finished".
Design record: `docs/task-pause.md`; details: `task_registry/CONTEXT.md` + `agent_scheduler/CONTEXT.md` + `agent/resume/CONTEXT.md` + `agent_state/CONTEXT.md` + `apps/evo_dash/CONTEXT.md`.
### Genesis Assistant (repo-less)

Genesis Assistant at `/assistant` (sidebar **Assistant**, `EvoDashWeb.HomeLive`) is a general-purpose Genesis operator: it understands the system — context tree, task lifecycle, agents, scheduler, models/config, dashboard — and helps the user control it (inspecting and driving tasks, pausing/resuming the scheduler, changing runtime or persisted configuration).
`GET /help` remains a 302 redirect to `/assistant` (query string preserved), so older links keep working.
`/assistant` runs ONE long-lived interactive agent session per conversation, addressed `/assistant?session=<agent_id>` (the agent id IS the chat id, so one worktree and prompt-cache identity per conversation), each user message delivered through `AgentScheduler.send_session_message/3` and live text/thinking/tool deltas applied via `HomeLive.Watch` + `HomeLive.Delta` (dropping `seq <= snapshot.seq`); the conversation list (idle/running/ended) is its own collapsible **Conversations** section in the app-layout sidebar (open while `/assistant` is the current page, below the Assistant entry), and the one-shot `:reflect` task remains the fallback.
It speaks as Genesis in the first person, answers in the user's language, and its prompt teaches the role, the capability inventory and copy-ready operator recipes over the exact admitted MFAs.
Source reading is a core benefit: source/context/history tools let it discover real API contracts instead of relying on fixed command facades.
The source root has TWO modes (`EvoGit.SelfReflectiveSource.source_mode/0`): a dev instance (`mix run`/`iex -S mix`/`mix phx.server`) reads the checkout it was built from (`:source`, detected by walking up from `Application.app_dir(:evo_git)` to `mix.exs` + `VERSION` + `apps/evo_git/mix.exs`), while a release reads the managed `<data_dir>/genesis-source` clone (`:release`); `reference_path/0` resolves the app-env override → `GENESIS_SOURCE_ROOT` → the running checkout in `:source` mode → the reserved VCT mount `vct:///genesis-source` when it holds a valid checkout → `source_dir/0`, so re-pointing the mount points a release at a different tree.
`clone/0`/`update/0` refuse in `:source` mode (`{:error, :running_from_source}`), and a release whose clone `VERSION` differs from the running version shallow-pulls it ONCE at boot (`sync_needed?/0` → `sync_now/0` in one unlinked best-effort process, gated by the app env `:self_reflective_source_auto_sync` and an `<source_dir>.auto-sync-version` stamp written only on success).
`EvoGit.Runtime.Assistant` is the interactive phase (build the repo-less spec, `start_session/1`, `await_close/2` for the session's lifetime, then `merge_and_report` once); `EvoGit.Agents.SelfReflective` + `EvoGit.Runtime.SelfReflective` remain the one-shot repo-less `:reflect` path (mode `"reflect"`, NO `:path`) with no worktree, git operations or subagent spawning.
Its single evaluation tool is `elixir_eval`, with fresh bindings and three authority tiers: **read** (Dune, read-only MFA whitelist, no approval) and **write** (Dune, known writes only, approval of the exact code) admit real APIs with their actual contracts — projected facades are optional conveniences, unlisted MFAs or wrong arities stay unavailable; **sudo** is unrestricted ordinary Elixir in the live VM, not a sandbox or OS root, and needs its own warning and explicit approval because it can affect processes, files and configuration without rollback.
Read/write refusals never imply escalation to sudo, and `CommandShell` is only the `run_command` tool's literal command registry, not an Assistant tool.
Assistant operator helpers admit `Config.list_settings/0`, `Config.show/0,1`, `Config.user_config/0`, `Config.config_path/0`, `VCT.projects/0,1` and `VCT.search/1,2` in the read tier, and `Config.update/1` in the exact-code-approved write tier; dotted-path config patches validate and preserve unrelated persisted settings, refresh the RAM snapshot, and require a separate approved `AgentScheduler.RemoteAPI.reload_config/0` to apply live scheduler settings.
The config helper contract lives in `apps/evo_git/lib/evo_git/config/CONTEXT.md`, and the evaluator authority contract lives in `apps/evo_git/lib/evo_git/agent/tools/elixir_eval/CONTEXT.md`.
Chat replies retain task status, streaming and collapsible thought process; the transcript is a display projection, not raw history — only user-authored turns (`EvoGit.Agent.MessageMarker`'s `metadata[:user_authored]`, with a `<objective>` unwrap) and one assistant bubble per reply, ordered per message, so the persona prompt, `<context>` block and injected notices never surface; a streaming turn keeps ONE bubble across tool calls and a silent finish reconciles once from history; chat state restores through `EvoDash.ChatHistory`, guides stay transient UI pushes, and the chat keeps a layout-stable column: approvals surface as a fixed-height strip above the composer plus a single-request modal dialog (exact-code write grants vs prominently warned sudo), a new request also raises a browser notification while the window is hidden or unfocused, and the transcript is stick-to-bottom with no animated scrolling.
Pending requests are recovered from the core on remount.
Execution feedback uses restrained phase/tool indicators with reduced-motion support and stable layout slots.
Browser notifications are explicit opt-in and clicking one opens the exact request's in-app Deny / Allow-once review, validated against both request identity and captured session/node scope; a click never authorizes code, and ordinary document notifications cannot provide portable native action buttons.
Notification permission/capability failures have localized feedback, stale notifications are closed, and approval review preserves exact-code write consent and prominent sudo warnings.
User guide: [Genesis Assistant](docs/genesis-assistant.md); contracts: `apps/evo_git/CONTEXT.md`, `apps/evo_git/lib/evo_git/agent/tools/elixir_eval/CONTEXT.md`, `apps/evo_dash/CONTEXT.md`, `apps/evo_dash/lib/evo_dash_web/live/home_live/CONTEXT.md`.
### Merge Conflict Check & Auto-Resolution (Review Page)

The review page checks merge cleanliness **asynchronously** and offers agent-driven auto-resolution.
**Async merge check**: on review load (and on merge-target change) `ReviewLive` spawns a supervised task calling `EvoDash.NodeContext.check_merge/4` → `EvoGit.Review.check_merge/3` — a **non-mutating dry-run** that resolves both refs (identical SHAs → `:clean`) and runs `git merge-tree --write-tree --name-only --no-messages <branch> <target>` (git ≥ 2.38): no worktree, nothing under `.genesis/`, refs untouched; exit 0 → `:clean`, exit 1 → `{:conflict, files}`, exit 128 → error.
**UI**: a merge-status block above the Merge button — checking → clean (green) → conflict (amber, file list + **Auto-resolve conflict** with phx-confirm) → error (renders nothing).
**Default merge target** (selector preselection and the per-repo/merge-all fallback): `EvoGit.Review.default_merge_target/1` — the branch HEAD is on (detached HEAD skipped), else the first existing of `main`/`master`/`dev`/`prod`, else the first local branch; mirrored by all three RPC layers.
**Auto-resolve** (counts as resumed): marks the original task `review_status: :continued` and starts a new `:evolve` task with `[path:, mode: "simple", objective:, starting_commit:, merge_from: <task_id>, merge_target: <branch>]`; `EvoGit.TaskRegistry.MergeContext.apply_merge_context/4` strips the merge keys, loads the previous task, seeds a workspace run's per-member `:workspace_bases` (or an ordinary task's `:starting_commit` from the previous end commit) and prepends a resolution-hints block (inspect `git log/diff base..end` and `base..target`; incremental milestone merges for hard conflicts), producing a reviewable `genesis/agent_*` branch whose merge is clean.
**Test seam**: `Application.get_env(:evo_dash, :merge_check_runner)`; exceptions rescue to `{:error, :check_failed}`.
Details: `apps/evo_git/CONTEXT.md` + `apps/evo_dash/CONTEXT.md`.
### Native Directory Picker (wx backend)

The dashboard's Browse buttons use **Erlang `:wx`** (`wxDirDialog`) on the Elixir backend, NOT Tauri: the `DirectoryPicker` hook pushes `"directory_pick"` → `ProjectsLive` (local node only) → `EvoDash.DirectoryPicker` (a GenServer serializing wx usage) → `"picker_result:<picker_id>"`, and wx picks are absolute paths that auto-submit the forms; Tauri's `pick_directory` is unused (Windows invoke fails after picking, macOS NSOpenPanel never presents), and wx-unavailable hosts (headless server, remote node, OTP without wx) show the manual-entry fallback.
`wx: :load` is listed explicitly in the `genesis`/`genesis_desktop` releases (`genesis_server` stays wx-free); the NIFs link wxWidgets 3.2 sonames, so AppImage bundling installs that runtime via apt on ubuntu-24.04.
Details: `desktop/src-tauri/CONTEXT.md` + `apps/evo_dash/CONTEXT.md`.
### ReqLLM Finch Connection Pool (LLM HTTP concurrency)

The ReqLLM Finch pool is **sized at boot** (`config/runtime.exs`): `count = EvoGit.ReqLLMPool.desired_count(total_concurrency)`, where the `max(total + 2, 8)` formula lives ONLY in `desired_count/1` (single source of truth — do NOT inline it) and `total_concurrency = max(Σ account-keyed concurrency, scheduler.default_llm_max_concurrency)` from `EvoGit.Config.resolve()`, counting each account once (its models and reasoning efforts share it).
**Pools are PER ORIGIN** — Finch materializes one pool per origin from the `:default` template (`size: 2`, lazily), so capacity = `count × 2` concurrent HTTP/1 streams per origin, NOT global; sum-based sizing is the provably safe upper bound.
**Runtime reconciliation is grow-only** (`EvoGit.ReqLLMPool`): resized on config changes and on Finch "excess queuing" errors (`max(ceil(effective * 1.5), 8)`), never shrunk (`Finch.set_pool_count` kills in-flight streams on shrink); it requires `start_pool_metrics?: true` (else `get_pool_status/2` enumerates no origins and reconciliation is a silent no-op) and tolerates lazy pools (`{:error, :not_found}` until an origin is used).
A runtime `default_llm_max_concurrency` override ALSO raises the scheduler's live per-account LLM slot pools (floor semantics; explicit account and in-peak limits stay authoritative).
Details: `config/CONTEXT.md` (full option table) + `apps/evo_git/CONTEXT.md` + `apps/evo_git/lib/evo_git/agent_scheduler/CONTEXT.md`.
### Peak/Off-Peak Hour Concurrency Scheduling (provider accounts)

Each `[[llm.providers]]` account may declare optional `peak_concurrency` (**`0` = hard pause**; every explicit in-peak value is exempt from the `default_llm_max_concurrency` floor), `peak_hours` (half-open `%{start: "HH:MM", end: "HH:MM"}` windows, `start > end` = overnight wrap, optionally scoped by `days` — `"mon".."sun"` and/or `"weekdays"`/`"weekends"`), `off_peak_days` (off-peak the ENTIRE day: normal `concurrency` 24/7, every window and `peak_concurrency` suppressed, wins over window `days`) and `timezone` (IANA, DST-aware; absent/blank → server local wall clock, never UTC).
Models and reasoning efforts within an account share these limits; distinct account IDs keep separate slot and exhaustion-backoff pools.
`EvoGit.PeakHours` is the **pure** single source of truth for parsing/validation and runtime math (`in_peak?/2,3`, `next_transition/2,3` — midnight day-boundary flips ARE transitions, `effective_concurrency/2,3`, `wall_clock_in/2`); the config schema delegates to it — do NOT re-implement window logic (needs `Calendar.put_time_zone_database(Tz.TimeZoneDatabase)` at boot).
`EvoGit.PeakHourEngine` (supervised after the scheduler) flips scheduler concurrency on start/timer/`"scheduler_config"` PubSub, one entry per account ID (`max(effective, default)` floor, zero stays zero); 0-capacity ENQUEUES slot requests instead of failing fast (granted on resume by `Slots.grant_pending_on_resume/1`; in-flight holders never evicted); clock seams `:peak_hours_now_fun`/`:peak_hours_utc_now_fun`.
An optional `off_peak_holidays` calendar id (currently only `"CN"`) makes a non-working calendar day off-peak for the WHOLE day — statutory holidays and weekends alike — while a 调休 make-up workday counts as a working day; `EvoGit.PeakHours.Holidays` holds the static 2025–2027 CN table (`calendars/0`, `supported_years/0`, `holiday?/1`, `make_up_workday?/1`, `non_working_day?/1`) and is extended yearly by editing data, deliberately with no dependency and no auto-update.
`EvoGit.Config.ProviderPresets` (`all/0`, `ids/0`, `get/1`, `for_provider/1`) is the pure built-in schedule registry (`deepseek-standard` with CN holiday awareness, `zai-glm-coding-plan`); its string-keyed `schedule` merges into a canonical account, providers with no published time-of-day policy have no preset, and nothing is ever applied automatically.
Dashboard: Settings → LLM provider profiles and `/welcome` share ONE step wizard (provider → auth → model → reasoning/schedule → test → done), the profile list is a compact account roster with one expanded detail panel, adding a model to an existing account repeats only the model step, and a recommended schedule is an explicit apply/undo affordance (absent/empty peak fields serialize as absent).
Details: `apps/evo_git/CONTEXT.md` (wake triggers, +100ms transition epsilon, 6h safety-net cap) + `apps/evo_git/lib/evo_git/agent_scheduler/CONTEXT.md` + `apps/evo_dash` settings CONTEXT.md.
### Managed Process & Tool-Execution Platform

Tool-call execution is owned by a managed platform, not by the agent loop.
`EvoGit.ToolRuntime.execute_batch/2` takes a `%Request{}` (agent/task identity, repo paths, role context, `max_timeout`) plus the model's indexed tool calls, partitions them on the serial-vs-parallel rule, acquires tool slots, runs each call in a supervised task with timeout/containment/output sanitization, and returns results in the unchanged `{index, tool_call_id, name, output}` shape; `EvoGit.Agent.ToolDispatch.batch_execute_tools/4,5` stays a thin delegator.
`EvoGit.ProcessManager` (supervised registry, every function total and `server:`-injectable) tracks each execution as an `%Execution{}` (identity, target, owner, backend/runtime, status, OS handle, exit/reason, stats, control log) with `track/attach/finish`, `list/get`, `sample/sample_all`, `signal/pause/resume/kill` (reason + actor recorded), `prune`, and PubSub topic `"processes"`; the field set is `process_manager/CONTEXT.md`'s.
`runtime` is the call's ORIGIN (`:foreground` = blocked on it, `:background` = an `EvoGit.BackgroundJobs` job); `backend` is how it is anchored — `:builtin` ran inside the BEAM (no OS identity, never sampled, control answers `{:error, :no_os_process}`), the sandbox values mean an external process.
Every terminal record carries ONE terminal-fact pair — `exit_code` (integer only for an external process that genuinely exited) plus `reason` (`:exited`, `:timeout`, `:invalid_arguments`, `:owner_died`, `{:killed_by, actor}`, `{:crashed, detail}`, `:no_os_process`) — mapped to `:completed`/`:failed`/`:killed`; an operator kill is authoritative over a racing natural exit.
Control is platform-independent behind `EvoGit.ProcessManager.Control` (systemd units, POSIX process groups, Windows `tasklist`/`taskkill` with pause/resume honestly `{:error, :unsupported}`); stats normalize to `%{cpu_time_ms, cpu_percent, memory_bytes, rss_bytes, pids, sampled_at}`, and owner death best-effort-kills and fails the execution.
The registry is node-local and in-memory (never stored, archived or aggregated; lost on restart), keeping terminal records for `:process_finished_retention_ms` (default 300 s) / newest `:process_finished_max_records` (200) while live records are never pruned.
The dashboard `/processes` page (plus a compact per-agent section in `/agents`) lists live and recent executions asynchronously and streams `"processes"` pushes with no polling; a `:builtin` row renders `—` for Target/Uptime/CPU/Memory with no control cluster, and every terminate/kill needs a non-empty reason.
Details: `apps/evo_git/lib/evo_git/process_manager/CONTEXT.md`, `apps/evo_git/lib/evo_git/tool_runtime/CONTEXT.md`, `apps/evo_dash/lib/evo_dash_web/live/processes_live/CONTEXT.md`, `docs/process-management.md`.
### SSH Remote Development

A VSCode Remote-SSH-like workflow: the local Phoenix dashboard controls a remote host's **single `genesis_server` instance** over an SSH tunnel via Erlang distribution.
The remote side is the ordinary dashboard server (HTTP always on) and no second process or unit exists: distribution is toggled **at runtime inside that same BEAM**, so a host that already ran `genesis start` never ends up with two instances and never restarts to become a remote target.
**Runtime toggle**: `bin/genesis remote start|stop|status|logs` drives distribution on the existing server through `EvoGit.DaemonControl` (atomic 0600 control request + `SIGHUP`, matching `SEQ` acknowledgement, durable intent restored at boot); `remote stop` detaches distribution only, `genesis stop` stops the server.
`EvoGit.RemoteConnection` delegates service control to the release CLI, never builds service-manager commands itself, and verifies the reported live distribution identity rather than trusting stale state files.
**Distribution**: `EvoGit.EpmdDist` is EPMD-less; `EvoGit.Distribution.pin_dist_port/1` pins the port at runtime enable, and the local dashboard auto-enables distribution and connects through an SSH loopback port-forward owned by `EvoGit.RemoteConnection`.
**Data access**: `:erpc.call/5` to `EvoGit.AgentScheduler.RemoteAPI` (native BEAM terms, no serialization); PubSub uses the cluster-aware `:pg` adapter.
**Dashboard RPC UX**: ALL node-aware data loads run OUTSIDE the LiveView process via `EvoDash.TaskSupervisor` + self-message + stale-guards — **no LiveView ever blocks on a cross-node `:erpc` call, and there is NO periodic polling anywhere** (push-based PubSub; per-page consumers: `apps/evo_dash/lib/evo_dash_web/live/CONTEXT.md`).
**Bootstrap vs Connect**: bootstrap installs the release, copies config, mints credentials and starts the server through the release CLI; connect only establishes the tunnel and distribution link.
SSH/SCP use CLI ports (not Erlang `:ssh`), remote commands are argv arrays, and `EvoGit.RemoteBootstrap.sh_wrap/1` uses `/bin/sh -c '<script>'` with single-quote-free POSIX inner scripts so non-POSIX login shells pass through; remote failures must retain useful stderr.
Connections target different hosts, one distribution identity per host (`genesis_remote_<id>@127.0.0.1`), and tunnel readiness is checked before `Node.connect/1`.
**Remote assets**: `EvoGit.RemoteBootstrap.download_url/1` deterministically returns `https://genesis.evox.group/dl/genesis_server_<platform>.tar.xz` (no network discovery); only glibc Linux variants are published.
Details: `apps/evo_git/CONTEXT.md` + `apps/evo_dash/lib/evo_dash/CONTEXT.md` + `rel/CONTEXT.md`.
### Desktop App Build Pipeline

`.github/workflows/build-desktop.yml` builds native desktop installers on every release (version tag `v*` or manual dispatch) and creates the release itself: all platform builds finish first, then `publish-release` creates a **draft** release with every artifact attached and flips it public as its FINAL step, so `releases/latest` never points at a release whose assets are still uploading.
Each platform job runs `mix release genesis_desktop` (native, `include_erts`) → copies the release dir to `desktop/src-tauri/resources/genesis-backend/` → `tauri build`; the headless `genesis_server` release is also built and uploaded as `.tar.xz` (linux x64/arm64, darwin arm64) — that tarball is both the headless dashboard server AND the SSH remote target.
**Five job groups** on native runners: `build-linux` (ubuntu-24.04 x64/arm64 → `.deb`/`.rpm`/AppImage/`.tar.gz`), `build-linux-server` (glibc `genesis_server` on ubuntu-22.04, musl disabled), `build-macos-arm64`, `build-windows-x64` (`.msi`/NSIS) and `publish-release`; toolchains are pinned via `OTP_VERSION`/`ELIXIR_VERSION` and the Tauri CLI comes from npm.
Details: `.github/workflows/CONTEXT.md`.
### Headless Server (CLI + install script)

Genesis also ships as a **headless server**: the `genesis_server` release runs BOTH apps under plain http (no Tauri shell, no `wx`), driven by the `genesis` CLI (`rel/overlays/bin/genesis` → `bin/genesis`).
CLI: bare `genesis` / `genesis serve [--ip A] [--port P]` runs in the foreground; `genesis start` daemonizes it (`systemd-run --user --unit=genesis-server`, launchd `com.genesis.server`, or setsid/nohup + pidfile) and waits for health; plus `status`, `logs [-f]`, `stop`, `restart`, `url`, `version`, `help`. Defaults are `127.0.0.1:9999`; service state lives in `<data dir>/server.env`.
`genesis update` (alias `upgrade`) self-updates in place: reads `latest.json`'s `server` map (or a pinned tag), refuses while the instance reports active tasks unless `--force`, downloads and sha256-verifies the tarball BEFORE stopping the service, extracts to a staged sibling, then stops → swaps atomically → restarts with the saved ip/port → verifies `/health` and rolls back on failure; a lock at `<data dir>/update.lock` serializes updates. `--check` reports only (`--json` one line; exit `10` = update available), plus `--version TAG`, `--wait N`, `--no-linger`, and `GENESIS_DOWNLOAD_BASE`/`GENESIS_DOWNLOAD_FALLBACK_BASE`.
`genesis remote …` toggles distribution on that SAME instance (see "SSH Remote Development").
On the Linux `systemd` backend `start` checks `loginctl` lingering and offers `loginctl enable-linger <user>` (TTY only, default yes; `GENESIS_LINGER=ask|yes|no`, `--no-linger`; every outcome is warn-only).
**Server mode** is baked (`server_release: true`) or forced by `EVOGIT_SERVER=1`: the endpoint binds `PHX_IP` (default `127.0.0.1`) and `PORT` (default `9999`), the URL host is `PHX_HOST` else the bind address, plain http with `check_origin: false`, `SECRET_KEY_BASE` from env or a persisted `<data dir>/secret_key_base`, logs to stdout/journald.
Installer: `curl -LsSf https://genesis.evox.group/dl/install.sh | sh` installs into `~/.local/share/genesis/server` and symlinks `~/.local/bin/genesis`; assets are `genesis_server_linux_x64.tar.xz`, `_linux_arm64`, `_darwin_arm64` — Windows headless is NOT supported in v1.
Details: `rel/CONTEXT.md` + `config/CONTEXT.md` + `scripts/CONTEXT.md` + `apps/evo_dash/CONTEXT.md` + `.github/workflows/CONTEXT.md` + `docs/server-update.md`.
### Auto-Update / Push-Update (tauri-plugin-updater v2 — implemented)

Desktop auto-update (design record: `docs/auto-update.md`) uses the official `tauri-plugin-updater` v2 in the Rust shell, **two-phase**: check/download/verify anytime, **apply is manual-click only and gated on task idle**.
Feed = static `latest.json` via the **genesis.evox.group `/dl/` Cloudflare proxy** (mainland-China reachable; payload `url`s and inline `.sig` ride the proxied manifest), with GitHub Releases as the upstream target; artifacts use the unversioned `/dl/<asset>` form only (tag-scoped routes ship from an external worker after a manual deploy).
**Rust shell**: `bundle.createUpdaterArtifacts: true`, `plugins.updater` endpoints, and the commands `check_update` (`up_to_date|available|not_configured|not_available|error`), `download_update` and `begin_update` (sets the watchdog update intent; on backend exit 0 the watchdog installs the staged payload and relaunches).
**Dashboard**: `EvoDash.UpdateStatus` hub (topic `"updates"`), a global on-mount hook + JS bridge (checks ~30s after startup then ~6h, auto-downloads after a successful check, sidebar dot on System), and `SystemLive`'s "Software Update" card.
**Apply**: "Restart & Update" → idle gate `list_task_ids([:running, :pending, :cancelling, :finalizing]) == []` (node-aware); busy → Defer / "Apply & gracefully stop tasks" (results preserved as `:cancelled`) / user-warned `force_kill_task/1`; then `begin_update` → `System.stop/0`. Desktop mode + local node only; Linux non-AppImage installs are **notify-only**.
**Headless self-update uses NO plugin** (`docs/server-update.md`): the release CLI owns the same shape — `genesis update --check` (exit `10`) then `genesis update`; deferred items (Windows Authenticode, Linux apt/dnf repos + GPG, dashboard-initiated/remote-node server updates, staged rollout) and activation state are tracked in `docs/auto-update.md`.
Details: `desktop/src-tauri/CONTEXT.md` + `.github/workflows/CONTEXT.md` + `apps/evo_dash/CONTEXT.md` + `docs/server-update.md`.
### NixOS Local Build

A root `flake.nix` supports NixOS local builds: `nix develop` (Erlang/OTP 29, Elixir 1.20, Rust, webkitgtk-4.1) and `nix build .#desktop` (the Tauri binary resolves the backend release via `sidecar_path::resolve_launcher`, the wrapper puts the GTK/WebKit/tray stack on `LD_LIBRARY_PATH`, and `genesis.nix` bakes a deterministic `releases/COOKIE`).
**Design decisions**: no `cargoHash` (Rust deps vendored from `desktop/src-tauri/Cargo.lock`); both derivations read `VERSION`; the manual hashes live in `genesis.nix`.
Build gotchas (tauri-build `bundle.resources` validation, the `checkPhase`/`postBuild` chmod workaround, the tray icon's writable `XDG_RUNTIME_DIR`) and the release-time `nix run .#desktop-smoke`: `nix/CONTEXT.md` + `desktop/CONTEXT.md`.
EGL is resolved from the flake's own `mesa` (`__EGL_VENDOR_LIBRARY_DIRS`), never the host's `/run/opengl-driver` — see `nix/CONTEXT.md` → "EGL / Mesa".
### Research Notes: PDF/DOCX → Plain Text Extraction (for LLM objective prompts)

**Status: plain-text, `.docx` and `.pdf` are IMPLEMENTED** as a FRONTEND feature in `EvoDash.AttachedFile` (`ex_pdf` a plain Hex dep of `:evo_dash`; password-protected → `{:invalid, …}`, image-only → `{:empty, …}`, no OCR), and the core `:evo_git` has NO prompt-file reader: conversion happens only on the LOCAL node, so the objective stays a `String.t()` end-to-end.
ReqLLM-native `:file` attachments are deliberately NOT used (uneven provider matrix); the optional `pdftotext` upgrade path remains future.
Details: `apps/evo_dash/lib/evo_dash/attached_file.ex` + `apps/evo_dash/CONTEXT.md`.

## Known Issues

- This file's Local half exceeds the 64 KB per-stage limit (`[:truncation, :context_max_bytes]`), so an agent assigned to `./` (root agents and repo-less Assistant sessions) sees it truncated inside `### Runtime Data Directory (tasks.sqlite)`; the later sections are reachable only by reading this file with `read_context` `scope: "local"`.
