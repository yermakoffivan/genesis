# Test Directory

## Intent

ExUnit suite for `:evo_dash`: the runner bootstrap, compiled `support/` helpers, and suites that mirror `apps/evo_dash/lib/`.
Test files live in `evo_dash/` and `evo_dash_web/` beside the code they cover; `mix test apps/evo_dash/test` from the umbrella root runs exactly this app's suite.
Case modules split between `async: true` and globally constrained `async: false` suites; the module census and the forcing global behind every sync module live in the Local scope.
The domain singletons (`EvoGit.Store`, `EvoGit.TaskRegistry`, `EvoGit.TaskInfo`, `EvoGit.VCT`) live in `:evo_git` and are tested there; per-test Store/TaskRegistry isolation is `EvoDash.Test.IsolatedTaskStore`.
`EvoGit.VCT` is the project registry and a PROJECT IS A WORKSPACE (`docs/workspace-model.md`): each row is a `%EvoGit.VCT.Link{}` — a `kind: "workspace"` link at `vct:///workspaces/<slug>` (`name`, `description`, ordered `members`) or a repository link at `vct:///projects/<basename>[-N]` (absolute OS `path`) — persisted in the shared store's `vct_links` table, capped by `EvoGit.VCT.max_projects/0` (100, oldest evicted, repository links only).

## Routing Table

- `support/` → `SettingsAwait` (the one evidence-based Settings await), `ConnCase`, `TestHelpers` (`flush_loading/4`), the directory-picker fakes, `IsolatedTaskStore`, `IsolatedVCT`, `ConfigDir` (+ its proof test), `PersistedConfig`, `FsCleanup` — `support/CONTEXT.md`.
- `evo_dash/` → domain-layer suites (ActiveTasks, ChatHistory, AttachedFile, NodeContext, DirectoryPicker, SafeCall, DesktopLifetime, UpdateStatus, SettingsUtils, MarkdownRender, ConnectionDiagnostics, ChatGPT*, ProjectGit, VCTScope) — `evo_dash/CONTEXT.md`.
- `evo_dash_web/` (root) → cross-cutting web suites (`helpers_test.exs`, `helpers_blob_preview_test.exs`, `theme_color_test.exs`, `model_label_test.exs`, `content_text_test.exs`, `draft_scope_test.exs`) — `evo_dash_web/CONTEXT.md`.
- `evo_dash_web/live/` → LiveView page suites and their support units — `evo_dash_web/live/CONTEXT.md`, plus the child contracts `live/projects_live/`, `live/home_live/`, `live/agents_live/`, `live/tasks_live/`, `live/review_live/`, `live/settings_live/`.
- `evo_dash_web/live_hooks/`, `evo_dash_web/components/`, `evo_dash_web/controllers/`, `evo_dash_web/plugs/`, `evo_dash_web/llm_setup/` → sibling suites documented in their own CONTEXT.md.
- Interactive-session, task pause/resume and workspace coverage maps → the matching sections below.
- In-shell height contract → `evo_dash_web/live/layout_height_contract_test.exs` pins the RENDERED half; `assets/css/layout_contract.test.cjs` (Node, outside `mix test`) pins the SOURCE half — detail: `../assets/css/CONTEXT.md`.
- Browser-side hook/workbench behaviour is outside ExUnit: run it with `node --test apps/evo_dash/assets/js/*.test.cjs apps/evo_dash/assets/js/hooks/*.test.cjs apps/evo_dash/assets/css/*.test.cjs`.

## API Surface

### `test_helper.exs`

`XDG_DATA_HOME` → `<tmp>/evogit_test_data`; the per-run database dir comes from `config/test.exs`'s `:evo_git, :data_dir` (`.../genesis-<os pid>-<unique int>`), shared by both umbrella apps within one run and unique per BEAM across runs.
`XDG_CONFIG_HOME` → a run-unique EMPTY dir, so nothing reads or writes the developer's real `~/.config/genesis` (the redirect is a no-op on macOS, where `EvoGit.Platform.base_dir/3` ignores XDG).
It is only the FALLBACK: a suite needing its own config dir isolates it per process (`EvoDash.Test.ConfigDir.isolate!/1` in `setup`) and never repoints the BEAM-global env var.
`ExUnit.after_suite/1` removes ONLY this run's own data dir and config dir, never the shared `<tmp>/evogit_test_data` / `<tmp>/evogit_test_config` parents (a concurrent run owns siblings).
Directory picker disabled so no native modal dialog can hang the suite, and `:evo_git, :nix_enabled` pinned `false` so `EvoGit.Nix.enabled?/0` never reads the developer's config or shells out to real nix.
Six CALL-TIME timer seams are shrunk: `:agents_live_flush_ms` (10), `:agents_live_commit_graph_tick_ms` (10), `:system_samples_seed_retry_ms` (10), `:flush_loading_poll_ms` (1), `:node_aware_reload_debounce_ms` (10) and `:llm_retry_backoff_base_ms` (25, an `:evo_git` seam, so a REAL provider retry costs 25 ms instead of ~1 s; only `async: false` modules may pin it).
Every seam is read at the call site via `Application.get_env(:evo_dash, key, <prod default>)`, so production timings are untouched when the block is absent.
The LLMDB catalog is warmed ONCE here (`LLMDB.Catalog.ensure_loaded!()`) before the parallel phase: its first touch is a `:global`-locked packaged-catalog parse that would wedge every scheduler caller for seconds.
The default-inert per-process config-dir seam is `Application.put_env(:evo_git, :config_dir_fun, {EvoDash.Test.ConfigDir, :resolve, []})`, the same `{m, f, a}` shape and dictionary key (`:evogit_config_dir`) `:evo_git`'s own helper installs.
`config/test.exs` additionally disables the system sampler and shortens the finalizing watchdog grace to 1 minute.
`ExUnit.start(capture_log: true)`.

## Notes for Agents — cross-cutting rules

### A summary `, N invalid` is ONE module's `setup_all` that RAISED
`invalid` has exactly one producer, `ExUnit.Runner.run_setup_all/4` (the `setup_all` runs in a `spawn_monitor`ed, never-linked process); a per-test `setup` failure and an `on_exit` (a pure ETS registration) can never invalidate a module.
The CLI formatter prints one yellow `?` per invalid test plus ONE `<counter>) <Module>: failure on setup_all callback, all tests have been invalidated` block, and the summary gains `, N invalid` with no `Failed:` line; grep for `failure on setup_all callback` to get the module and exception.
The `setup_all` process cannot be killed from this suite, so an invalid block always means a RAISE in its body: `System.cmd`/`File.*!` in the git template builders, `Application.put_env/3` (a `:application_controller` call whose timeout is FIXED at 5000 ms), or `GenServer.call(EvoGit.AgentScheduler, …)` (`NodeContextSessionTest` only).
Read the named module and stack trace — the invalid count alone cannot identify a failing fixture.

### Console output must be zero stray lines
`capture_log: true` is WINDOW-based (ExUnit swaps the `:default` handler only while ≥1 test runs), so a Logger line emitted in a between-test gap by a global/async process prints to the console.
Any test that triggers logged work from a process OUTSIDE the test process (TaskRegistry crash, offloaded Store read, `:llm_not_configured`, provider request, remote-connection warning, desktop-lifetime watcher) must capture the trigger AND await that work inside the same window, using `ExUnit.CaptureLog.capture_log/2` for fire-and-forget work and `with_log/2` when the return value is also asserted.
Never silence noise by raising the global Logger level; the one leak class the suite structurally prevents is a `EvoGit.TaskRegistry` read worker calling a store that is being stopped, so keep `IsolatedTaskStore`'s ordered teardown.

### Keep the suite VM undistributed
The dashboard suite requires `node() == :nonode@nohost` throughout: `LiveHooks.NodeAware.on_mount/4` captures `@current_node` once, so starting distribution mid-run can route an already-mounted local page through `:erpc`.
Core's `EvoGit.DistributionTest` exercises real distribution in a separate OTP `:peer` and never changes this VM's node identity.
`EvoGit.RemoteConnection.connect/1` can start the real manager (which enables distribution) when its registry lookup misses, so a fake-backed test saves a per-test target id, `start_supervised!`s the fake under that exact id, and awaits fake receipt before teardown.
A hand-injected `{:node_selected, id}` only patches the URL; it does not start a connect.
Per-site detail: `evo_dash_web/live/CONTEXT.md` and `evo_dash_web/live_hooks/CONTEXT.md`.

### Deterministic waits (no fixed sleeps, no tight windows)
Bounded polls run at a 1–2 ms cadence written as a bounded `receive … after … -> :ok end`; a `Process.sleep` remains only as a poll cadence in older page suites or as producer/stub latency.
A `receive … after N` INSIDE an injected runner/stub is a handshake-lost valve, not an await, and keeps its own budget.
`refute_receive`/`refute_push_event` may use a 0 ms window ONLY after a drain or `:sys.get_state` round-trip has provably completed the mailbox; a timed NEGATIVE window is dead time unless the claim itself is timing, so prefer a structural witness read through `assigns/1`.
Tens-of-milliseconds negative windows stay (a short negative window can only false-PASS, never flake) and are never shortened when the window IS the detection mechanism; positive assertions keep generous second-scale timeouts so real breakage fails loudly.
Witness idioms, each proven non-vacuous in place: a monotonic counter/flag written INSIDE the same callback that spawns the work (`chat_fetch_seq`, `approval_responses[id]`, `send_pending`/`send_in_flight`); the `Task.Supervisor.children(EvoDash.TaskSupervisor)` set filtered by `:"$callers"` (registered synchronously before the click returns, and proof of delivery only when a child WAS spawned); a sole-sender serial worker parked in its idle `receive` (`Process.info(pid, :current_function)`).
A positive async sidebar-load result is awaited with a bounded `assert_receive` on the exact payload — the assertion, not a child-exit witness, is the authority on the outcome.
A loader request is never left UNSETTLED: a twice-failed spawn settles itself with `{:error, {:spawn_failed, reason}}` (one `Logger.warning`) and the stale-guarded handler keeps the last-known state, so an unspawned load can never masquerade as a lost message; settling at least once is the contract, not exactly once.
`assigns/1` is a synchronous `:sys.get_state(view.pid, 30_000)` round-trip and Erlang guarantees per-sender ordering, so `send(view.pid, msg)` followed by any `assigns/1` read is already synchronized.
Always pass an explicit 30 s timeout to every `:sys.get_state/1` read and every `render_async/2` call whose target can be starved (the 5 s default exits the test on this shared host); every await budget is a 30 s module attribute.
`EvoDash.TaskSupervisor` never stops children per test, so a child can outlive its test: `system_live_test.exs` ends every test with `terminate_owned_tasks!(self())` (owner-filtered children + `terminate_child/2`), and `EvoDash.UpdateStatus.reset/0` restarting its generation at 0 means a leaked watchdog is never a licence to keep leaking.

### Seam scoping — per-process overrides replace global app env
An injectable `:evo_dash` seam that a page or its supervised load task consumes is resolved by `EvoDash.Seam.get/2`, which walks the CALLER's spawn chain (own dictionary, then `$callers`, then `$ancestors`) before app env, so `EvoDash.Test.Seam.put/2` (TEST process dictionary only) lets two `async: true` modules install different fixtures for the same seam at once; `EvoDash.Test.Seam.delete/1` clears one mid-test.
Do not install a page-consumed runner seam with `Application.put_env/3`: that is BEAM-global, reaches every mounted page in the VM, and is the residual cross-test failure mode this rule removes.
The one exception is a seam consumed by a BOOT-time singleton with no test ancestry — today only `EvoDash.DirectoryPicker`'s `:directory_picker` / `:directory_picker_module`, still set on app env and serialized.
A fixture owned by a RAW `spawn/1` consumer (no `$callers`/`$ancestors`) is installed INSIDE the spawned fun with `Process.put/2`, which the workers it starts inherit through `$callers` — that is how `agents_stream_watch_lifecycle_test.exs` keeps its watch/unwatch fixtures while staying async.
The runner/override seams are named for what they replace and are read at CALL or SPAWN time: `:agents_list_runner`/`:agents_config_runner`/`:agents_history_runner`, `:agents_commit_graph_runner`, `:tasks_page_load_runner`/`:tasks_page_load_hook`, `:projects_async_load_runner`, the `:review_*_runner` family (`:review_merge_runner`, `:review_reject_runner`, `:merge_check_runner`, the archive runners), `:node_context_process_rpc`/`:node_context_vct_rpc`, `:github_runner`/`:github_issues_runner`/`:github_issue_markdown_runner`, `:update_check_runner`, the `:source_*_runner` family and `:platform_os_override`/`:nix_available_override`; page-consumed ones go through `EvoDash.Test.Seam.put/2`, app-env-only ones (`:directory_picker*`) through `Application.put_env/3`.
Proof: `test/evo_dash_web/live/projects_live/seam_scope_test.exs` (precedence order, both chain legs, dead-pid skip, a mounted page and a sibling process resolving different values, no app-env write).

### Mount funnels — a page-load result must never clobber test-driven state
Some LiveViews spawn an `EvoDash.TaskSupervisor` child at mount or on a `handle_params` patch whose result message REPLACES assigns with the mount-time snapshot, so apply the file-local funnel right after `live/3` (and after the relevant `render_patch/2`) BEFORE driving any event: `settings_live_test.await_mount_async_loads/1`, `review_live_test.flush_review_load/2` + `settle_debounced_task_reload/1`, `projects_live_test.await_async_loads/1`, `tasks_live_test.flush_tasks_load/2`, `settings_live_agents_test.mount_settings/1` → `await_view_async_loads/1`.
They locate this mount's children by the view pid in the child's `:"$callers"` entry, wait for those pids to exit, then `render(view)` drains the queued apply; the `:"$callers"` filter is load-bearing, because waiting on EVERY supervisor child made each mount pay its whole deadline.
A funnel must EXCLUDE the pids the page declares long-lived (the inspector's serial `StreamWatch` worker in `assigns[:inspector_stream_worker]`), because such a child cannot exit while it is attached.
The trailing `render/1` is load-bearing: LiveViewTest relays queued `push_event`s only when the proxy applies a diff.
`EvoDashWeb.TestHelpers.flush_loading/4` is a loading-marker poll bound, not a `$callers` monitor, and `render_async/2` does NOT await supervisor children — which is why these helpers exist.
Reuse one of these helpers instead of re-deriving the race.

### Definition order inside a test file is load-bearing
`mix test` starts the ExUnit async runner BEFORE requiring the test files, and ExUnit registers a module from its `@after_compile` hook, so the runner may run a module's first tests while the REST of the same file is still compiling.
Any module used at RUNTIME (a seam target, a stub connection/adapter, a helper or agent role) must therefore be defined ABOVE the first test module in its file, or live in a compiled `test/support/*.ex` module; a helper still unloaded makes the seam degrade into a bogus product error (`Code.ensure_loaded/1` answers `{:error, :nofile}` for an in-memory module).
Only an `async: false` TEST module may sit below another test module (ExUnit drains every async module before it runs a sync one), never a helper.
A helper whose position is load-bearing states it in a short comment beside its `defmodule`; the files that depend on this ordering are listed in the Local scope.

### Flipping a module to async exposes run-wide-store hazards
Every suite shares ONE `EvoGit.Store`; only the `IsolatedTaskStore` users swap it, so a test that sweeps globally — `clear_finished_tasks/0`, retention/cleanup sweeps, deleting rows it did not create — removes another module's live fixture and belongs in an `async: false` module.
`EvoGit.VCT` is a run-wide, store-backed SINGLETON by default but INSTANCE-SEAMED: `EvoGit.VCT.server/0` reads `:evogit_vct_server` from the calling process and `EvoDash.VCTScope` resolves that key along the spawn chain, so `EvoDash.NodeContext`'s project-registry functions honour the designated instance from a mounted LiveView and its supervised load tasks.
`projects_live_test.exs` therefore runs every test against a PRIVATE registry (`EvoDash.Test.IsolatedVCT.isolate!/1`, global `EvoGit.PubSub` shared deliberately) and `projects_live/overview_test.exs` does the same, adding the `:node_context_vct_rpc` transport seam with `Process.put/2` because `Overview.load/2` calls `NodeContext.physical_path/2` in the CALLER process.
Suites that do NOT isolate assert only their own per-test-unique rows and clean up exactly those.
The matching quiet-side rule: a `refute_push_event`/`refute_receive` about a `"tasks"` broadcast is conclusive only when no async module can publish one.

### Async review actions — every review test must await the settle
`ReviewLive` runs every review action through `spawn_action/4` (supervised task) and applies it in `handle_info({:review_action_result, task_id, node, action, ref, result})`, so a `render_click` proves dispatch only.
Any test asserting action-derived state (a repo's `resolution`, `local_repo_resolutions`, `review_status`, the completion banner, the hub snapshot) MUST call `await_review_action_settled/1` after the click; it polls `review_action == nil` and returns a fresh render (a stopped view settles with `""`).
`settle_debounced_task_reload/1,2` is still required before the NEXT mutation click and before durable reads, and the multi-repo aggregate `review_status` is persisted by a SEPARATE action spawned once the last repo settles — so a banner assertion waits for the persisted status, then settles, then polls a FRESH `render(view)`.
Full contract: `evo_dash_web/live/review_live/CONTEXT.md`.

### Async Assistant sends — every Assistant test must await the settle
The send/start and stop/cancel RPCs settle ASYNCHRONOUSLY in the LiveView process (`{:chat_send_result, seq}`, `{:chat_stop_result, …}`, `{:chat_finish_result, …}`), so `render_submit`/`render_click` return BEFORE the page applied the answer and `assert_receive` cannot observe a view-targeted message.
Await the settle through the view's assigns (`send_in_flight`/`send_pending` via a bounded `wait_until/2`, or the expected status/flash for control paths); `await_reflect_terminal/0` alone is NOT a settle signal.
`assigns/1` observes state only between callbacks, after the whole result callback (optimistic rollback, one-shot `:reflect` fallback, flash) has run.

### Push-based event contract testing
Events are injected by hand: `{:task_updated, id, status, node()}`, `{:task_deleted, id, node()}`, `{:agent_updated, id, changed_fields, node}` (whose `changed_fields` is a KEYWORD LIST — guard with `is_list`/`Keyword.has_key?`), `{:system_sample, node, seq, sample}`, `{:remote_connection_status, id, status_map}`; foreign-node events must be asserted ignored.
The `"config"` topic is a real ProjectsLive subscription: the strongest test writes the isolated `config.toml` and lets `EvoGit.Config.Cache.reload/0` broadcast `{:config_reloaded, node, dir, generation}`, while repeat/older-generation and foreign-node guards are driven through `handle_info/2` on a hand-built socket (a global broadcast cannot serve as a "nothing spawned" probe — count batches instead).
Stale-guard paths are driven by injecting the pages' own result messages: `{:tasks_page_loaded, seq, node, result}`, `{:agents_data_loaded, …}`, `{:agents_refresh_result, seq, node, result}`, `{:system_checks_result, result}`, `{:system_samples_seeded, seq, node, result}`, `{:chat_history_loaded, node, seq, id, msgs}`, `{:chat_task_loaded, node, seq, id, result}`.
The event table itself: `apps/evo_dash/CONTEXT.md` → "Push-based event contract".

### Global state inventory and isolation
Boot-created process-wide hubs shared by ALL suites: `EvoDash.ActiveTasks` (`:evo_dash_active_tasks`, process-less pure ETS keyed by node context), `EvoDash.ChatHistory` (`:evo_dash_chat_history`), `EvoDash.AccentCache` (`:evo_dash_accent_cache`, keyed by connection-target id) and the `EvoGit.AgentScheduler` tables; none is per-test scoped, so an EXACT-contents assertion is safe only against writers that cannot run concurrently.
`EvoDash.ActiveTasks`: an async-visible clear deletes ONLY the local context (`EvoDash.ActiveTasks.invalidate(nil, node())`, never whole-table `reset/0`), which `EvoDashWeb.ConnCase` and every `async: true` whole-page suite do; whole-table `reset/0` survives ONLY inside `async: false` modules.
`reset/0` is `:ets.delete_all_objects`, so one module's wipe can delete another's per-test-unique `{target, remote_node}` snapshot — a unique KEY cannot defend a table-wide wipe.
`EvoDash.ChatHistory` is written by every connected `/assistant` mount, so every connected `/assistant` mount is `async: false`; a new async `/assistant` mount would race the exact-global reader `evo_dash/chat_history_test.exs`.
`EvoDash.AccentCache` has no live victim: only `appearance_test` resets it and its reads use keys that same module wrote.
Per-test `EvoGit.Store`/`EvoGit.TaskRegistry` isolation is `EvoDash.Test.IsolatedTaskStore.isolate!/1`: its migrated template is built ONCE per run and finished immutably (SQLite's late WAL cleanup would otherwise change its on-disk identity inside a later snapshot window), `seed_isolated_database!/2` restores 0600 on each per-test copy, and `isolated_task_store_test.exs` pins the contract.
Every other store-touching suite writes whole-store-safely: per-test unique ids (`System.unique_integer/1`), assertions scoped to those ids, and an `on_exit` deleting through the DIRECT store (`EvoGit.Store.delete_task(EvoGit.Store, id)` — never a `TaskRegistry` cast, which broadcasts on `"tasks"`).
`EvoGit.VCT` loads its link table ONCE at boot and `IsolatedTaskStore.isolate!/1` swaps the store without reloading it, so a suite needing a private table boots `EvoDash.Test.IsolatedVCT` instead of reloading the singleton.
`XDG_CONFIG_HOME` is process-global but no suite writes it: the config dir resolves per process through the `:config_dir_fun` seam (`EvoDash.Test.ConfigDir.isolate!/1`; own dictionary, then `$callers`, then `$ancestors`), proven by `support/config_dir_test.exs`.

### Per-test config dirs — cleanup drains supervised writers before removing
`EvoDash.Test.ConfigDir.isolate!/1` (installed from a `setup` block) gives a test its own `<tmp>/<prefix>-<os pid>-<int>-<random>` dir and keeps the module `async: true`; the pid and random components are load-bearing, because `System.unique_integer/1` is unique only WITHIN one BEAM, so never name a temp fixture with a bare integer.
`isolate!/1`/`isolate_module!/1` is that directory's ONLY removal owner: `on_exit` is LIFO, so a suite's own raw `File.rm_rf!` for the same dir runs FIRST with no drain and loses the race.
The removal first waits, monitor-based and bounded, for every `EvoDash.TaskSupervisor` child attributable to the dir (registrar in its spawn chain, a chain that resolves the dir, or a pid recorded in the dir's `.evodash-owners/` registry), then removes the tree through `EvoDash.Test.FsCleanup.rm_rf!/2` with that drain re-run as `:before_attempt`.
A test must RELEASE a blocking stub/worker it started, because a drain that has to wait is paid serially outside every reported timing; the full invariant is `support/CONTEXT.md`.

### Async policy
Census is by MODULE (the unit ExUnit parallelises, not the file) and a file can appear more than once; the sync inventory is in the Local scope.
ExUnit drains ALL async modules before starting any sync one, so a flip is unsafe only when a module shares a MUTABLE global with another ASYNC module.
A Settings pin that asserts what a SAVE persisted reads through `EvoDash.Test.PersistedConfig.user_config/0` (one forced reload of the test's own directory), never the bare `EvoGit.Config.user_config/0` term: the snapshot map is a BEAM-global entry per config DIRECTORY.
Config-directory isolation is NOT a sync reason (the seam is per process, and LiveViewTest sets a view's `$callers` to the test pid), and neither is a page-consumed runner seam (resolved through `EvoDash.Seam.get/2` on the caller's spawn chain, so another test's fixture cannot reach this page).

### Async first — test runtime is part of test quality
New tests default to `async: true`; an unnecessary `async: false` module is a defect, because the sync phase is serial and every future cycle pays its full cost.
Prefer event-driven synchronization and bounded polls over fixed sleeps, and ONE mount driving a state machine over many mounts of the same page.
ExUnit parallelises across MODULES, never within one, so splitting one long file into several modules is what shortens the run.

### Test-file `try/rescue`
Allowed — and encouraged — in `on_exit`/teardown cleanup, because a teardown failure must not mask a real test failure; each such rescue carries a brief comment explaining why.
Forbidden around assertions or the behavior under test: if an assertion would fail, the test must fail loudly.

### LiveViewTest limits
`render/1` cannot see `:sys.replace_state` mutations (the test proxy renders its own cached `html_tree`); drive the real event path or send the actual `handle_info` message, never direct state surgery for a transient state.
Prefer clicking the rendered ELEMENT (`element(view, sel) |> render_click()`, no values) over `render_click(view, event, %{"id" => …})`: an explicit value set masks a broken component contract, and every `phx-value-*` must be snake_case (a kebab attribute arrives hyphenated and silently produces a `FunctionClauseError` in a snake_case handler).
`function_exported?/3` does NOT load a module, so a test asserting an export calls `Code.ensure_loaded!/1` first.

### Pins that must not be weakened
The force-kill error flash asserts the msgid `"Failed to force kill task"` (`tasks_live.ex`) — never widen it to the generic `"Failed to cancel task: %{reason}"` wording.
Modal idiom: `render_click(view, "request_X")` opens (assert the title string) and `render_click(view, "cancel_X")` closes (refute); local-VM-tearing handlers are exercised via `SystemLive.handle_event/3` on a hand-built `%Phoenix.LiveView.Socket{}` with a non-local `current_node` (RPC degrades to `:ok`), and the local VM-killing paths are intentionally untested.
Dropdown idiom: the menu content stays in the DOM (CSS-hidden) and tests assert the click-catcher overlay appearing/disappearing.
Color pins: `theme_color_test.exs` is the ONLY file asserting color VALUES (exact OKLCH strings per mode, `default_color/0`, `#rrggbb` hash output); `helpers_test.exs` pins DaisyUI token classes and the Adwaita status scheme; accent swatches are distinguished ONLY by the `ring-base-content/70` fragment, never a generic `ring-2`.
Nothing in this tree asserts theme-toggle markup, `dark:` variants or generated CSS assets, and chart series are CSS vars, never hex literals.
`:cancelling` colour/dot pins live in `helpers_test.exs`, `tasks_live_test.exs` and `system_live/charts_test.exs`; `:awaiting_input` colour/dot pins (cross-status distinctness included) live in `helpers_test.exs`, and its Cancel/Force-kill ranges in `components/task_card_components_test.exs`.

### Model-profile OAuth credential status is pinned at PAGE level
`live/settings_live/auth_status_test.exs` pins the credential verdicts and `AuthStatus.classify/2` (`{:error, {:managed_file_unwritable, _}}` → `:unwritable` exactly) at PAGE level, including the guard on `SettingsLive`'s REQUIRED `auth_statuses={@auth_statuses}` forwarding into `SettingsComponents.category_section/1` (dropping it renders every line neutral).
The mount-time credential load is ASYNC, so baseline assertions await the RENDERED verdict through `await_baseline_verdict/2`.

### Genesis Assistant evaluator approvals
ONE fixed-height `#approval-status-bar` plus ONE `<dialog id="approval-dialog">` showing ONE request at a time — NO stacked card list.
Pure render contracts live in `approval_dialog_render_test.exs` (async; no `/assistant` mount, so it never writes `EvoDash.ChatHistory`), state-machine contracts in `home_live/approval_workflow_test.exs`, and mounted flows in the sync `home_live_test.exs`.
Only a request the chat OWNS auto-opens and notifies (`genesis-approval`); the suites pin the TASK-LESS session (ownership by `agent_id` or the scheduler-MINTED `task_id`, NO `tasks` row), byte-exact code, `phx-value-request_id` + a whitelisted `phx-value-decision`, the request's `:warning` once, and `target_text/1` reading `:target_node`.
Detail: `live/home_live/CONTEXT.md` → "Approvals".

### Speed ↔ quality control
Component level: `#mode-speed-capsule` with `#quality-level-fast`/`-balanced`/`-high_quality` `.capsule-stop` buttons and exact `aria-pressed`/`.capsule-stop-active` strings.
Trigger/panel contract: `.capsule-main` shows the short `mode_label/1` label, `mode_description/1` appears ONLY as the trigger `title`, and the subrow reads "Mode · <short label>".
Page level: `select_quality_level` moves the assign and threads `:quality_level`, and `task_submit` submits the REAL rendered form with no hand-built `mode` param (the hidden `name="mode"` field is the only source).

## Interactive-session coverage

`/assistant` is ONE long-lived interactive session per conversation (`?session=<agent_id>`), `:awaiting_input` its non-terminal idle status, and `/help` a 302 alias preserving the query string; per-contract detail → `evo_dash_web/CONTEXT.md`, `live/home_live/CONTEXT.md`, `live_hooks/CONTEXT.md`.
Atom-exact ranges, never widen: Cancel `[:pending, :running, :awaiting_input]`, Force kill `[:running, :awaiting_input, :cancelling, :pausing, :paused]`, Pause `[:running, :pausing]` (hidden for `session_mode: "interactive"`, offered when absent), Resume `:paused` ungated.
`/server/status` and the update gate stay busy on exactly `[:running, :pending, :finalizing, :cancelling, :pausing]`: `:pausing` blocks and participates, `:paused` neither blocks nor is waited on.
`pause_kind` is the **18th** task-summary key, and every per-task action runs off-process behind the page's ONE `action_busy` map.
The update wind-down ASKS idle `:awaiting_input` sessions to close via `close_session/3`, drops a stuck one after the grace polls and never force-kills one; the `session_mode` filter narrows rows AND the SQL total through `PageLoad.filters/1` → `Filters.where_session_mode_filter/2`.
Tasks page suite inventory: `evo_dash_web/live/tasks_live/CONTEXT.md`.

## Task pause/resume coverage map

Dashboard pause/resume coverage splits by surface: card controls, `action_busy` gating and the clean/dirty paused explainer in `components/task_card_components_test.exs`, page handlers/flashes/filters in `live/tasks_live_test.exs`, badge/dot colour families in `helpers_test.exs`, the update busy set in `live/system_live_test.exs` and `controllers/server_status_controller_test.exs`, the sidebar live partition in `components/layouts_test.exs`, the `NodeAware` active partition in `live_hooks/node_aware_test.exs`, the workbench history status inventory in `live/projects_workbench_test.exs`, RPC passthrough in `evo_dash/node_context_test.exs`, the MCP tool surface in `evo_dash_web/plugs/mcp_test.exs`, and Assistant mini-card labels in `live/home_live/assistant_message_test.exs`.
Paused explainer/resume-caveat copy is pinned VERBATIM only in `task_card_components_test.exs` (the clean/nil snapshot line, the `:dirty` headline naming the cut-off in-flight tool call and its three causes, the thaw line, the dirty `data-confirm` string and the Pause button `title`) and the Tasks page pause-modal body only in `tasks_live_test.exs`; no other suite asserts that copy.
No dash test covers a paused task's agent roster or archive.

## Workspace coverage map

A project IS a workspace (`docs/workspace-model.md`): one immutable `vct:///workspaces/<slug>` point, an editable `name`/`description` and an ORDERED member roster of real git repositories executed as ONE agent scope.
The point is BOTH the draft scope and the admission path (`EvoDashWeb.DraftScope.exec_path/1`); `DraftScope.path/1` stays OS-only and the draft/`sessionStorage` keys are unchanged.
Registry/palette/form: the flat entry maps and the one-row-per-workspace palette in `live/projects_live/workspaces_test.exs` + `components/project_components_test.exs`, the `workspace_entries/1,2` roster read in `live/projects_live/workspace_entries_test.exs`, the member editor in `live/projects_live/workspace_editor_test.exs`, and path→workspace activation (`workspace_for_path/2` / `create_workspace/4,5` off-process through `WorkspaceEdit.resolve_open/2`) in `live/projects_live/project_flow_test.exs` + `live/projects_live_test.exs`.
Task start: `live/projects_live/task_submit_workspace_test.exs` proves `TaskSubmit.build_opts/6` sends the workspace POINT as the admission `path` with no foreign-repo opt, settles genesis to evolve and REFUSES a workspace with zero resolved members; `live/projects_workbench_workspace_test.exs` refutes every retired foreign-repo control, and `live/projects_live/physical_path_test.exs` covers the point→physical-path read.
Runs: the task card's workspace contract (display name, member-count badge, VCT point line, ordered roster, labelled workspace context commit, no Pause) and the per-member repository badges live in `components/task_card_components_test.exs`, the Tasks page pause refusal for a workspace run in `live/tasks_live_test.exs`, the per-member Review page in `live/review_live/CONTEXT.md`, and the export `workspace` head block in `controllers/task_export_controller_test.exs`.
Result shape: the STRING-keyed `repos` map (one entry per roster member including an unchanged one with a nil branch, the primary mirrored into the top-level `commit_sha`/`branch_name`, plus `vct: %{"point", "commit_sha"}` for the workspace context commit) is pinned in `task_card_components_test.exs` (`Repos.result_repos/1`, `task_repos/2`), `live/tasks_live_test.exs` ("task result repos dimension") and `live/review_test_helper.exs`'s `seed_workspace_task!/3` (ordered roster from `workspace_member/4` + a string-keyed result `repos` map, wrapped by `review_live_test.exs`'s `create_multi_repo_review_task!/2`).
Legacy tasks (no `:workspace` opt) still yield exactly ONE `"primary"` entry and render the single-repo view unchanged; no suite seeds a foreign-repo opt, and the only `virtual_node: true` fixtures are historical rows proving the retired wording never renders.

## Provider-profile redesign regression coverage

Per-suite contract detail is owned by the child docs (components, Projects, Assistant, Welcome, Settings).
Root-only rules: a mounted Settings save decides success by the AUTHORITATIVE READ, never by the writer's acknowledgement alone (`live/settings_live/CONTEXT.md` → "Save receipts").
Canonical provider fixtures need a NONEMPTY nested `models` list containing the configured default, and the UI-only `default_model_name` never persists.
Positive remote URL/resume mounts drive the REAL supervised workspace-open path (`ProjectFlow.request_open/3` → `WorkspaceEdit.resolve_open/2`) with the `:node_context_vct_rpc` transport seam designated for the test process; a non-nil target with the local BEAM identity is intentionally pending and that guard is never bypassed.

## Lifecycle and asynchronous test contracts

Mounted Assistant recovery (vanished sessions, retryable Watch failures, exactly-once silent-finish reconciliation through an authoritative final Watch snapshot, never an unscoped history result) → `live/CONTEXT.md` → "Mounted Assistant lifecycle and recovery" + `live/home_live/CONTEXT.md`; those tests stay sync because of the mounted suite's shared ChatHistory and runner seams.
Terminal handoff (`{:agent_stream_closed, agent_id, snapshot, seq}`) is consumed at the pure watch, mounted inspector, mounted Assistant and real Session boundaries, pinning authoritative final messages/thinking/activity/status plus stale ownership/sequence rejection; neither the synthetic nor the real-stream suite establishes production scheduler removal.
`agents_live_test.exs` — its 40 ms negative `tasks_reload_pending` sample is a GLOBAL-quiet claim and lives in the sync `agents_live_task_broadcast_test.exs`; that window IS the detection mechanism, so never widen it to hide a re-arm.
`agents_live_test.exs` — `send_agent_message` resolves the call-time `:agents_send_message_runner` seam (default `&EvoDash.NodeContext.send_user_message/3`); exactly ONE test drives the real delegate, the rest pin optimistic bookkeeping.
A TIMED-OUT worker or scheduler call is not the core's answer: retry helpers key on the `{:exit, {:timeout` flash text, and the stalled-scheduler state is pinned separately.

## Constraints

Follow standard Phoenix conventions: mirror `lib/` under `test/`, name files `*_test.exs`, and use `EvoDashWeb.ConnCase` for connection-based tests.
Support modules live in `support/` and are auto-compiled through `elixirc_paths(:test)` in `apps/evo_dash/mix.exs`.
All task persistence in tests goes through `EvoGit.Store` (SQLite) — no other storage format.

## Known Issues
`evo_dash_web/live/projects_live_test.exs` GitHub coverage intermittently stalls on an EMPTY `#workbench-github-owner` with the cause in PRODUCTION, not the test: an un-cleared `detect_key` latch in the GitHub owner (confirmed, load-bearing) plus a second independent top-bar stall where a stale transport-cache roster suppresses the read.
Do NOT mask it test-side (no forced refresh, no re-navigation, no widened budget); the timeout diagnostics name the stalled half — detail and the minimal lib fix live in `evo_dash_web/live/CONTEXT.md` → "Known Issues".

<!-- genesis:local -->

## Local: async inventory and suite runtime

Sync modules and the global that forces each (per-file evidence in the child docs):

| File → module | Forcing global |
|---------------|----------------|
| `evo_dash/active_tasks_test.exs` | junk sentinel shapes in the `{nil, node()}` `EvoDash.ActiveTasks` key that async whole-page mounts seed from |
| `evo_dash/chatgpt_stream_test.exs` → `EvoDash.ChatGPTStreamTest` | BEAM-global `:evo_git, :config_dir_fun` override pointing at a `EvoGit.TestSupport.ChatGPTFixture` config dir |
| `evo_dash/isolated_task_store_test.exs` | terminates/restarts the process-global `EvoGit.Store`+`TaskRegistry` pair and asserts ABSOLUTE properties of the replacement |
| `evo_dash/project_git_test.exs` → `EvoDash.ProjectGitTest` | the process-global `EvoGit.VCT` link table (links a real repo, forgets it) |
| `evo_dash/runtime_config_test.exs` | OS process environment (`PHX_SERVER` / `EVOGIT_DESKTOP` / `EVOGIT_SERVER` / `EVOGIT_REMOTE_DAEMON` / `RELEASE_NAME`; `HOME` / `XDG_DATA_HOME` / `APPDATA` redirected per test), `:evo_dash` `:desktop_release`, and `:evo_git` `:config_dir_fun`; evaluates the REAL `config/runtime.exs` |
| `live/tasks_live_test.exs` | `EvoDash.Test.IsolatedTaskStore.isolate!/1` (the singleton NAME) |
| `live/home_live_test.exs` | `isolate!/1` + `EvoDash.ChatHistory` (every test mounts `/assistant`) + `EvoGit.AgentScheduler` `model_profiles: []` + per-test `:approval_responder`/`:source_*_runner`/`:home_session_*` seams |
| `live/home_live/browser_upload_test.exs` → `EvoDashWeb.HomeLive.BrowserUploadTest` | mounted `/assistant` writes the process-wide `EvoDash.ChatHistory` (reset in setup) |
| `live/home_live/task_picker_test.exs` → `EvoDashWeb.HomeLive.TaskPickerTest` | `EvoDash.ChatHistory` + `EvoDash.Test.IsolatedTaskStore.isolate!/1` |
| `live/home_live/watch_readiness_test.exs` → `EvoDashWeb.HomeLive.WatchReadinessTest` | BEAM-global `:home_agent_watch_runner` / `:home_agent_unwatch_runner` / `:home_agent_watch_start_timeout_ms` seams shared with the async HomeLive suite |
| `live/real_stream_consumers_test.exs` → `EvoDashWeb.RealStreamConsumersTest` | scheduler account pools/pause state, `EvoGit.PeakHourEngine`, mounted HomeLive's `EvoDash.ChatHistory`/`ActiveTasks`; file-local SSE fixture, no `llm_call` override |
| `live/projects_live_test.exs` → `ProjectsLiveSyncTest` | global-quiet `refute_push_event` after a `"tasks"` publish; the `clear_task_history` run-wide sweep; `:sys.suspend(EvoGit.TaskRegistry)`; the `:directory_picker` config; a `/assistant` mount; six zero-timeout `task_notification` refutes |
| `live/projects_live/project_flow_test.exs` → `ProjectFlowVctTest` | the `EvoGit.VCT` link table (a BEAM-global singleton on the run-wide store that every mounted page reads); it forgets only the row it created |
| `live/projects_live/workspaces_test.exs` → `EvoDashWeb.ProjectsLive.WorkspacesTest` | the run-wide `EvoGit.VCT` link table it reads without isolating (its member fixtures live there) |
| `evo_dash/node_context_test.exs` → `EvoDash.NodeContextVctTest` | the same `EvoGit.VCT` link table; per-test-unique basenames, forgets exactly its own rows |
| `evo_dash/node_context_test.exs` → `EvoDash.NodeContextSessionTest` | call-time `:agent_exchange_llm_call` seam, app-global `EvoGit.AgentScheduler` `model_profiles`/`llm_model` (`setup_all`), and the BEAM-global `:evogit_sched_meta`/`:evogit_agent_summary` rows + `TaskRegistry` casts/PubSub broadcasts from a yield → close cycle |
| `live/settings_live_test.exs` → `SettingsLiveGlobalStateTest` | `:nix_available_override` + `:platform_os_override` (also written by async `platform_info_test`) + `EvoGit.AgentScheduler.pause/resume` + the `"scheduler_config"` broadcast |
| `live/settings_live/navigation_test.exs` → `EvoDashWeb.SettingsLive.NavigationLiveTest` | the same BEAM-global `:platform_os_override` + `:nix_available_override` app-env seams |
| `live/system_live_test.exs` → `SystemLiveSyncTest` | `:platform_os_override` (async peer); the `EvoDash.UpdateStatus` hub + `:update_*`/`:desktop_quit_stop_fun` seams; `AgentScheduler.pause` + `"scheduler_config"`; ETS counters in process-global `:system_samples_runner`/`:source_status_runner` closures |
| `live/agents_live/task_navigation_test.exs` → `EvoDashWeb.AgentsLive.TaskNavigationTest` | shared scheduler summary rows and AgentsLive runner overrides used by async `AgentsLiveTest` |
| `live/projects_workbench_test.exs` → `EvoDashWeb.ProjectsWorkbenchConversationTest` | seeds process-wide `EvoDash.ChatHistory`, whose async suite asserts exact contents |
| `live/projects_workbench_test.exs` → `EvoDashWeb.ProjectsWorkbenchVctTest` | reads the run-wide `EvoGit.VCT` link table without isolating (pins only its own rows) |
| `live/agents_stream_integration_test.exs` → `EvoDashWeb.AgentsStreamIntegrationTest` | BEAM-global `:agents_list_runner` / `:agents_config_runner` / `:agents_history_runner` app-env seams shared with async `AgentsLiveTest` (its watch/unwatch fixtures are chain-scoped) |
| `live/agents_live/load_data_model_label_test.exs` | writes the `:agents_list_runner` app-env seam, which the ASYNC `agents_live_test.exs` drives for its page loads |
| `live/agents_live_task_broadcast_test.exs` | the shared `"tasks"` PubSub topic: a NEGATIVE "no debounce armed" sample cannot survive a concurrent module's local-node broadcast |
| `live/welcome_live_test.exs` → `WelcomeLiveTest.TaskBroadcast` | publishes `{:task_updated, …}` on the global `"tasks"` topic (arms every mounted page's NodeAware debounce) |
| `live/welcome_complete_live_test.exs` → `TaskBroadcast` | same `"tasks"` broadcast |
| `live/review_live_test.exs` → `ReviewLiveMergeTest` | task-mutating merge/reject clicks broadcasting on `"tasks"` |
| `live/review_live_test.exs` → `ReviewLiveAutoResolveTest` | same (`start_task` + `set_review_status` clicks) |
| `live/review_live_test.exs` → `ReviewLiveSyncTest` | same, plus writes `:review_archive_runner`/`:review_archive_agent_runner` (owned by the ASYNC `ReviewLiveArchiveTest`), `PATH`, and the LOCAL `{nil, node()}` ActiveTasks key |
| `live/review_virtual_node_test.exs` → `ReviewLiveWorkspaceActionsTest` | task-mutating per-member merge/reject clicks broadcasting on `"tasks"` |
| `live_hooks/node_aware_test.exs` → `NodeAwareTest` | exact LOCAL `{nil, node()}` ActiveTasks reads + `Process.unregister(EvoGit.TaskRegistry)` + `isolate!/1` + the `:home_session_list_runner` seam (shared with async `SessionListTest`) |
| `live_hooks/update_status_test.exs` | the `EvoDash.UpdateStatus` hub + `:update_notify_only_override`/`:desktop_quit_stop_fun` seams shared with async `evo_dash/update_status_test` and `desktop_quit_test` |
| `controllers/page_controller_test.exs` | writes junk sentinel shapes into the `{nil, node()}` ActiveTasks key |
| `evo_dash_web/plugs/mcp_test.exs` → `EvoDashWeb.MCPTest` | process-global `EvoGit.AgentScheduler` state (snapshot/restore around `genesis_reload_config` reloading it from an invalid config); per-process config dir; only a `not_found` task read |
| `live/processes_live_test.exs` → `EvoDashWeb.ProcessesLiveTest` | the app-env seams `:processes_page_load_runner` / `:processes_control_runner` and broadcasts on the global `"processes"` PubSub topic |

Remaining levers, in the order they would pay off (each one is a PRODUCTION change, since every surviving sync module is blocked by a BEAM-global singleton):
- Scoped/per-task `EvoGit.TaskRegistry` broadcasts → the three `"tasks"`-publisher review modules, the two `TaskBroadcast` tests and `ProjectsLiveSyncTest`'s broadcast half.
- Per-process `EvoGit.Store`/`TaskRegistry` instances → `tasks_live_test`, `home_live_test`, `NodeAwareTest`'s store half, `task_picker_test` and `isolated_task_store_test`.
- A per-process `EvoDash.ChatHistory` seam → `home_live_test`, `browser_upload_test`, `task_picker_test`.
- Per-process seams for the `EvoDash.ActiveTasks`/`EvoDash.UpdateStatus` hubs and for `:platform_os_override`/`:nix_available_override` → `active_tasks_test`, `page_controller_test`, `update_status_test`, `SettingsLiveGlobalStateTest`, `NavigationLiveTest`, `SystemLiveSyncTest`.
- Per-process seams for the remaining `:agents_*_runner` / `:home_agent_*` app-env keys (`:agents_list_runner` / `:agents_config_runner` / `:agents_history_runner` are still read straight from app env) → `AgentsStreamIntegrationTest`, `AgentsLive.TaskNavigationTest` and `WatchReadinessTest`; a per-agent/per-test exchange-engine seam (or a per-test `EvoGit.AgentScheduler` instance) → `NodeContextSessionTest`.

Files whose helper/module DEFINITION ORDER is load-bearing (fake `ConnectionManager`/stub modules above every test module): `projects_live_test.exs`, `settings_live_test.exs`, `settings_live_agents_test.exs`, `system_live_test.exs`, `welcome_live_test.exs`, `welcome_complete_live_test.exs`, `tasks_live_test.exs`, `home_live_test.exs`, `node_context_test.exs`, `task_export_controller_test.exs`, `live_hooks/appearance_test.exs`, `live_hooks/node_aware_test.exs`, `live/settings_live/navigation_test.exs` and `review_live_test.exs`.

### Suite runtime: what actually costs time
No hidden per-test tax (a click is 20–100 ms, `enable_expensive_runtime_checks: true` is COMPILE-time only, `EvoDash.Test.IsolatedTaskStore` ≈6.5 ms per call): app boot per `mix test` (~3–4 s), the SERIAL `async: false` phase, and a PARALLEL phase floored by the largest async module are the real costs.
The FIRST test in a BEAM pays a one-time ~1.7–1.9 s warm-up (first `AgentScheduler {:update_config, …}` + LLMDB catalog build), so a lone file always shows one bogus outlier that must not be "fixed".
FLOORS (do not re-investigate without new evidence): the `/assistant` mount suite ≈7 s (4–15 ms per mount), `ProjectsLiveSyncTest` ≈900 ms, a ~1 ms per-test repo copy + 8 git calls per `/review` mount, and the 500-entry archive renders.
Click the rendered ELEMENT, never a view-level `render_hook/3` (a whole-page diff per click); moving a suite out of the serial tail is the one test-side transformation that shortens a run.
Production-side inflators need an `apps/evo_git`/`lib` change, not a test change: `AgentScheduler.handle_call`'s synchronous catalog derivation, `config_map/1`'s per-call PATH scan, `EvoGit.Review.default_merge_target/1`'s extra `git show-ref`, and `ReviewLive`'s TWO `LoadData.load` per mount.
This host is SHARED: timings swing 10–30× on load, so compare same-session A/B runs.
