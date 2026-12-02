# LiveHooks — On-Mount Hooks

## Intent

Phoenix LiveView on-mount hooks registered globally by the `live_view/0` macro in `evo_dash_web.ex` (`apps/evo_dash/lib/evo_dash_web.ex:52-57`).
Six hooks — `SetLocale`, `NodeAware`, `Appearance`, `DesktopQuit`, `UpdateStatus`, `Guide` — apply to ALL LiveViews (including Welcome/WelcomeComplete) automatically; no per-LiveView opt-in.
`NodeAware` also owns the shared app-layout sidebar's data loads — the Active Tasks lists and the Conversations (Genesis Assistant session) list.

`WorkbenchPage` is registered separately by the workbench live session, not by the global macro.

## Routing Table

None — leaf directory.

## API Surface

### `EvoDashWeb.LiveHooks.WorkbenchPage` (`workbench_page.ex`)

The hook initializes the page's scope with its mount transport; on connected workbench pages it projects existing sidebar assigns to the shell without changing page assigns or starting loaders.
The live-session on-mount hook attaches before the view's global hooks; parameter hooks run before the page's `handle_params/3`, and WorkbenchPage checks scope after the resulting page/layout render.
The subscription must carry a binding for the same transport and the current rendered scope; a same-transport scope mismatch returns `{:workbench_shell_scope_rejected, binding}` to the shell.
An accepted binding receives an immediate projection, then only changed projections while its saved scope is current; a render with stale scope drops that binding until a fresh handshake.
An atom-node `{:vct_updated, node}` broadcast refreshes the page's `WorkbenchGitHubOwner` only when `NodeAware.event_from_current_node?/2` matches.
Independently of the page's node, the hook sends `{:workbench_shell_registry_refresh, binding, node}` to the shell for a current binding because the registry can show multiple connected hosts; the shell filters by the hosts it displays.
`ProjectsLive` keeps its own `"vct"` subscription and receives the broadcast for its page-owned registry data; other workbench pages subscribe once at connected mount and consume the broadcast in the hook.

### `EvoDashWeb.LiveHooks.SetLocale` (`set_locale.ex`)

Restores the Gettext locale from the HTTP session into each LiveView process.

- **Problem**: the `Locale` plug sets `Gettext.put_locale/2` during HTTP requests, but LiveViews run in their own BEAM processes where the process dictionary is empty.
- **Solution**: reads `session["locale"]` on mount and calls `Gettext.put_locale(EvoDashWeb.Gettext, locale)`.
- **Default**: `"en"` when the session carries no locale.
- **Fifteen languages** are supported: ar, de, en, es, fr, id, it, ja, ko, pt, ru, th, vi, zh_CN, zh_HK.

### `EvoDashWeb.LiveHooks.NodeAware` (`node_aware.ex`)

The "spatial glue" for SSH Remote Development node-aware navigation — on-mount setup plus helpers used by LiveViews and the shared layout.

**Async remote connect**: remote-node connections start through `initiate_remote_connect/2` (spawns on `EvoDash.TaskSupervisor`, returns the socket unchanged); never call `EvoDash.NodeContext.connect/1` inline in a LiveView/LiveComponent.
Terminal outcomes arrive ONLY as `"remote_connections"` broadcasts (`{:remote_connection_status, target_id, %{phase:, node:, last_error:, target:, bootstrap_stage:}}`) handled by `handle_connection_status/2`, so `{:ok, _}` results need no socket action.
Only connect FAILURES are self-messaged to the view: `{:remote_connect_result, target_id, {:error, reason}}` (pages must handle it — narrow clause or catch-all — or the remote-connection gate never reconciles) plus `{:node_aware_refresh_connections, target_id}`, which the attached hook consumes via `refresh_remote_assigns/2` to re-derive `:connection_statuses` (and `:remote_status` for the viewed node) on arms that never broadcast.
Both the spawn (`Task.Supervisor.start_child/2`, a `GenServer.call` that exits when the supervisor is down) and the connect call run inside `EvoDash.SafeCall`, so an unreachable/hung target surfaces as `{:error, {:exit, reason}}` (an unexpected return shape as `{:error, {:unexpected_result, value}}`) instead of silently killing the spawned task; `initiate_remote_connect(socket, nil)` is a no-op.

**On-mount setup**:
- `assign_new/3` seeds `:current_node`, `:current_node_name` ("Local"), `:current_node_id`, `:remote_status` with safe local defaults.
- `:remote_targets` and `:connection_statuses` seed from the same transport's `EvoDash.WorkbenchSidebarCache` `:remote_context` snapshot or `[]` / `%{}`, with a separate async bookkeeping refresh on connected mount.
- `:running_tasks` and `:pending_tasks` seed synchronously from the single `EvoDash.ActiveTasks` hub, including on first Assistant render.
- `:active_tasks_seed` records the displayed scope: `{nil, node()}` for explicit local, `{target_id, beam}` for connected remote, `{:pending, {target_id, node()}}` for a known pending mount, or `nil` when no seed is eligible.
- A known pending mount reads its exact target key, never the local or former remote key, without authorizing any pending task load or result.
- `:tasks_node_loaded` starts at `{nil, node()}` for explicit local mounts and `nil` otherwise, so the first params pass does not duplicate a local mount fetch but does fetch once when a requested remote resolves to an available scope.
- The Active Tasks and remote-context sequences start at zero, and the Conversations rows/loading/error/sequence start at `[]`, `false`, `nil`, and zero.
- The `:node_aware_active_tasks` `:handle_info` interceptor attaches on both mount paths, and only connected mounts subscribe to `"remote_connections"` and `"tasks"`.
- The connected mount refreshes node bookkeeping for all scopes and both sidebar lists for explicit local requests; requested remote scopes wait for `assign_node/3` to resolve availability.

**Async node-context load** (`request_remote_context_load/1` → `{:node_aware_remote_context, seq, node_id, node, {:ok, {targets, statuses}} | {:error, reason} | {:error, {:spawn_failed, reason}}}`) — the ONLY loader for `@remote_targets` / `@connection_statuses`, spawned once per connected mount and again on `:remote_targets_changed`:
- captures the view pid, node context and next `:remote_context_seq`, bumps the seq assign, and spawns (spawn `SafeCall`-guarded, re-attempted ONCE) a task running ONE `EvoDash.SafeCall.run/1` around `{EvoDash.NodeContext.list_targets(), EvoDash.NodeContext.connection_status()}`.
- When both spawn attempts fail, the CALLER settles the request with `{:error, {:spawn_failed, reason}}` plus one `Logger.warning` (never left unsettled), and `handle_remote_context_result/2` keeps the last-known targets/statuses exactly like any other failed load.
- `connection_status/0` fans out over every live connection manager (`GenServer.call`, own timeout) and can BLOCK or EXIT — `SafeCall` turns either into `{:error, reason}`, and the result message is ALWAYS sent.
- `handle_remote_context_result/2` (public, pure socket-in/out) drops the result when `seq != :remote_context_seq`; on a match it applies `{:ok, {targets, statuses}}`, assigning each field only when it is a list / map respectively (else keeping the last-known value), then caches the pair via `EvoDash.WorkbenchSidebarCache.put(socket, :remote_context, {targets, statuses})`.
- Any other payload (including `{:error, reason}`) leaves the previous assigns untouched — an RPC failure must never blank the node selector.
- The node context is deliberately NOT part of this guard (targets/statuses are node-independent bookkeeping), unlike the sidebar's `{node_id, node}` guard.
- Later changes arrive as `"remote_connections"` broadcasts — there is NO polling.
- Every inline `get_target/1` / `connection_status/1` lookup on the resolution path is `SafeCall`-wrapped with a safe fallback: `safe_get_target/1` degrades a failing registry → `:local`, `remote_status/1` → `%{phase: :disconnected, last_error: nil}`.

**Active Tasks scope and refresh**:
- The feed is cross-project for the resolved node; the selected project, workspace, Assistant session, and draft are not hub keys, and there is no separate `workbench_scope` client event for it.
- `assign_node/3` and remote gate updates synchronize `:active_tasks_seed`; leaving an available scope replaces both lists immediately from the new exact warm hub key or clears them for a cold or gated destination.
- A pending mount seed can survive resolution to the same pending target, but a transition from an available scope does not read a pending key.
- A remote target is available only when its connected status advertises the already resolved BEAM node; pending, unresolved, same-BEAM aliases, and changed advertised identities do not display the previous scope or load tasks.
- Every connected mount catches up even on a warm cache because terminal broadcasts do not replay; local fetches start on mount, resolved remote fetches start on the first params pass, and unchanged params or duplicate connection statuses do not launch another catch-up read.
- `load_running_and_pending_tasks/1`, `assign_active_tasks/1`, and `reload_tasks/1` use the same supervised loader, which bumps `:tasks_load_seq` and does not replace rows while refreshing the same scope.
- The loader uses `EvoDash.SafeCall` for the task fetch and spawn, retries a failed spawn once, and reports `{:node_aware_active_tasks, seq, node_id, node, result}` even for a spawn failure.
- `handle_tasks_result/2` accepts only the latest request for the currently available seeded scope, clears `:tasks_reload_pending` for an accepted outcome, and keeps the last-known rows on `{:error, reason}`.
- A successful `{:ok, {running, pending}}` or legacy bare `{running, pending}` is sanitized before it writes the message's exact `{node_id, node}` key via `EvoDash.ActiveTasks.put/4` and updates both assigns; gated and stale results do neither.
- `fetch_active_tasks/2` uses the statuses-filtered `TaskRegistry.list_tasks_summary/1` locally and `EvoDash.NodeContext.list_tasks_summary/2` remotely; the socket wrapper `fetch_active_tasks/1` is retained.
- `partition_active_tasks/1` separates live task statuses (including idle interactive sessions and the pause pair) from `:completed` tasks with nil review status and a review route, sorted newest first by `finished_at || started_at` with a Unix-epoch fallback.
- `show_review_button?/1` admits completed, failed, and cancelled tasks except `:reflect`, without reading the result or branch; failures and cancellations therefore have a review route but do not enter the triage bucket.
- The component filters out interactive sessions from both task sections because Conversations is their one sidebar surface.
- Sanitization on the hub read and async apply drops non-map entries and preserves valid summary maps.

**Async sidebar "Conversations" load** — `SessionList.sync_context/1` runs on the connected explicitly local mount; `sync_context/2` gets the previous assigns after `assign_node/2` resolves the node or the gate is updated, so it can distinguish unchanged scope from a transition.
Requested remote scopes wait for resolution rather than seeding local rows.
`SessionList` owns its separate context guard, scoped same-transport seeding, and clearing old rows on scope or availability changes (see `live/home_live/CONTEXT.md`).
The task debounce and Assistant actions share `SessionList.refresh/1`; no polling or gated loads.
The attached hook consumes the nested `{{:session_list_loaded, seq, node}, result}` and returns `{:halt, SessionList.applied(socket, seq, node, result)}`; stale or gated results are dropped.

**Debounced task reload** (trailing-edge 300 ms, node-filtered): `handle_task_info/2` routes `"tasks"` broadcasts through `debounce_task_reload/1`, coalescing bursts into one trailing-edge reload.
- **Event contract** (from `:evo_git` on `EvoGit.PubSub` topic `"tasks"`): `{:task_updated, task_id, status, node}` (status atom `:pending|:running|:finalizing|:cancelling|:awaiting_input|:pausing|:paused|:completed|:failed|:cancelled`, or `nil` for review-only mutations) and `{:task_deleted, task_id, node}`.
  The status value is never inspected here — EVERY node-matching update reloads — so a new non-terminal status (e.g. the `:running → :pausing → :paused` sequence) reaches the sidebar with no change to this hook.
- **Node filter**: every event carries the publishing BEAM node atom and only updates the UI when it matches the viewed node identity (`event_from_current_node?/2`: local → `node()`, remote → the daemon's node atom). Foreign-node events are dropped in `handle_task_info/2` BEFORE the debounce is scheduled — socket unchanged, `:tasks_reload_pending` NOT set, no `:node_aware_reload_tasks` message — protecting every page reload and ProjectsLive's browser-notification diff from cross-node leakage.
- `debounce_task_reload/1`: while `:tasks_reload_pending` is truthy the broadcast is dropped; otherwise it schedules `Process.send_after(self(), :node_aware_reload_tasks, debounce_ms)` and sets the flag. `debounce_ms` is resolved AT CALL TIME from `:node_aware_reload_debounce_ms` (`Application.get_env(:evo_dash, :node_aware_reload_debounce_ms, 300)` — test seam, 300 ms in production).
- `reload_tasks/1` spawns the async sidebar load then clears `:tasks_reload_pending`; LiveViews handle the message with `handle_info(:node_aware_reload_tasks, socket)` → `{:noreply, NodeAware.reload_tasks(socket)}`.
- **Per-LiveView handlers** (all route `{:task_updated, _, _, _}` / `{:task_deleted, _, _}` into `handle_task_info/2` first, so the node filter applies): TasksLive = async page load + sidebar + clear-pending; ProjectsLive = CUSTOM: project-settings refresh when its panel is open + local-only browser-notification diff (`list_task_ids([:completed, :failed, :cancelled])` + per-new-id `get_task/1`) + `load_running_and_pending_tasks/1` + `clear_task_reload_pending/1` (never `reload_tasks/1`); ReviewLive = sidebar always + broadcast-guarded async review reload ONLY when the broadcast's task id matches the reviewed task; AgentsLive, SettingsLive, SystemLive = sidebar only.

**Node-context writers**:
- `assign_node/3` synchronously resolves the current node and its status from the same manager read, while `on_mount/4` seeds safe local defaults.
- `assign_node(socket, params, preserve_unresolved?: true)` is used by the Assistant, Projects, and Agents to keep an unresolved requested id gated with `%{phase: :error, error: :not_found}` instead of falling back to local.
- `handle_connection_status/2` syncs sidebar gates on status updates without assigning a new BEAM identity inline and patches the currently selected target path when that identity needs to be re-resolved.
- The raw `{current_node_id, current_node}` identity remains in `:tasks_node_loaded` for pages such as TasksLive, while `:active_tasks_scope` additionally requires a currently available node.

**Review-action refresh (`EvoDash.ActiveTasks.invalidate/2`)** — a review-status mutation (merge/reject/resume/ignore success paths in `review_live.ex`, plus auto-resolve's `:continued` marking in `ReviewLive.MergeCheck.handle_auto_resolve/1`) removes the task from the sidebar's pending-review partition, so the acting LiveView calls `EvoDash.ActiveTasks.invalidate(current_node_id, current_node)` — the same `{node_id, node}` pair the hub keys on — AFTER `set_review_status` and BEFORE `push_navigate` (shared private `invalidate_active_tasks/1` in `review_live.ex`; `merge_check.ex` calls `invalidate/2` directly).
Deleting that context's snapshot means the destination mount's FIRST PAINT cannot show the pre-action snapshot.
- **Local destination**: the hub key is empty → no stale review candidate on first paint; the unconditional connected-mount local fetch then populates the corrected lists (invalidate is first-paint polish, not the refresh trigger).
- **Remote destination**: the fresh mount seeds empty lists from the invalidated key; the first available `assign_node/3` resolution still starts the catch-up fetch.
- **Mounted pages** refresh through the core's `{:task_updated, task_id, nil, node}` broadcast → 300 ms debounce → node-filtered reload.
- Partial-failure branches (merge/reject with any failed repo) stay on the page and do NOT invalidate — the broadcast path refreshes them.

**Statuses API**: `EvoGit.TaskRegistry.list_tasks_summary/1` (statuses `\\ []`), `list_tasks_summary_by_path/2`, `EvoDash.NodeContext.list_tasks_summary/2` and `EvoGit.RemoteNode.list_tasks_summary/2` push the statuses filter down to SQL (`WHERE status IN (...)`). Keep using the statuses-filtered form — it is the cheapest sidebar query.

**Helper functions** (called by LiveViews):

| Function | Purpose |
|----------|---------|
| `assign_node/2,3` | Reads `?node=` in `handle_params/3`, resolving it to a saved+connected target or falling back to `:local`; sets the node-context assigns synchronously, owns the `:tasks_node_loaded` dedup guard, and triggers the async sidebar + Conversations loads on a context change. |
| `current_node_display_name/1` | Display name for the current node. |
| `node_query_param/1` | `%{node: id}` for threading the node through navigation URLs. |
| `handle_connection_status/2` | Updates connection bookkeeping and sidebar availability, and patches the current URL when the selected target connects, disconnects, or advertises a changed BEAM identity. |
| `handle_node_selected/2` | Builds the `push_patch` for a different node selection by putting `node=<id>` INTO the page's CURRENT query string — see "Node-switch URL rule" below. |
| `handle_task_info/2` | Routes task PubSub messages into the trailing-edge 300 ms debounce. |
| `debounce_task_reload/1` | Trailing-edge debounce — see "Debounced task reload". |
| `reload_tasks/1` | Executes the debounced reload: spawns the async sidebar load and clears `:tasks_reload_pending`. |
| `clear_task_reload_pending/1` | Clears `:tasks_reload_pending` without reloading (ProjectsLive ends its custom reload with it). |
| `load_running_and_pending_tasks/1` | Public async sidebar-load entry point (spawns, returns the socket unchanged); used by `on_mount/4`, `assign_node/2`, `reload_tasks/1` and ProjectsLive's reload. |
| `assign_active_tasks/1` | Public async sidebar reload for ProjectsLive's task-mutation handlers (task_submit, cancel_task, clear_task_history, delete_task, GitHub-issue fix); same spawner. |
| `fetch_active_tasks/2` | Context-based (`current_node`, `current_node_id`) node-aware fetch callable from the spawned task (`/1` is the socket wrapper). It can EXIT, so only call it inside `EvoDash.SafeCall.run/1`. |
| `initiate_remote_connect/2` | Async connect entry point (SafeCall-guarded spawn + call); never blocks, and its failure arms self-message. |
| `handle_tasks_result/2` | Sidebar result seam (pure socket in/out): drops mismatched node/seq results; on a match clears `:tasks_reload_pending`, applies `{:ok, {running, pending}}` (assign + hub write) and keeps last-known state on `{:error, reason}`. |
| `handle_remote_context_result/2` | Node-context result seam (pure socket in/out): `seq`-only guard, per-field-typed apply plus cache write, last-known values kept on error/odd payloads. |
| `handle_info/2` | Attached `:handle_info` hook — `{:halt, socket}` for `{:node_aware_active_tasks, ...}` (→ `handle_tasks_result/2`), `{:node_aware_remote_context, ...}` (→ `handle_remote_context_result/2`), `{{:session_list_loaded, seq, node}, result}` (→ `SessionList.applied/4`), `{:node_aware_refresh_connections, target_id}` (→ `refresh_remote_assigns/2`) and `:remote_targets_changed` (→ `request_remote_context_load/1`); `{:cont, SessionList.refresh(socket)}` for `:node_aware_reload_tasks` (the page's own task reload must still run); `{:cont, socket}` for all other messages. |

**Node-switch URL rule** — a node switch is view-PRESERVING: `handle_node_selected/2` rebuilds the URL from the page's `@current_path`, so that assign must carry the CURRENT query string (path + `?…`) when the page's state lives there — `TaskCardComponents`-style filter pages keep `/tasks?status=needs_review&session=interactive`, Settings keeps `?category=`, Agents keeps the selected agent.
`node=<id>` is put INTO the existing query string: a previous `node` key is REPLACED (never duplicated), every other pair is kept VERBATIM (the query is spliced as text, never decoded/re-encoded, so an already-encoded value such as `q=needs%20review` survives byte-for-byte), empty segments are dropped (no stray `?`/`&&`), a path with no query becomes exactly `<path>?node=<id>`, and selecting `"local"` REMOVES the `node` key (the bare path when it was the only param).
`handle_connection_status/2` obeys the SAME rule: its transition patch splices `workbench_reconnect_params` + `node` into `@current_path`'s query instead of appending a second `?`, so a filtered `/tasks?status=needs_review` keeps its filter across a connection-status change.

### `EvoDashWeb.LiveHooks.Appearance` (`appearance.ex`)

Global on-mount hook applying the VIEWED node's configured accent color to the app shell; registered AFTER `NodeAware`, BEFORE `DesktopQuit` (`evo_dash_web.ex:54`), with `Guide` LAST.
The local read is `EvoGit.Config.resolve([:appearance, :accent_color])` (schema default `"blue"`, validated against `EvoGit.Config.Schema.Definitions.accent_palette/0` via the compile-time `@known_accents` attribute).
`EvoDashWeb.Layouts.app` declares `attr(:accent_color, :string, default: "blue")` and sets `data-accent-color={@accent_color}` on the `#app-layout` shell, activating the `[data-accent-color="<name>"]` rules in app.css (un-layered author CSS after the daisyUI `@plugin` blocks) that retarget `--color-primary` / `--color-accent` within that subtree.

- **Per-node accent cache (`EvoDash.AccentCache`, `lib/evo_dash/accent_cache.ex`)** — a boot-created named public ETS table (no process, created by `EvoDash.Application.start/2` next to `:evo_dash_active_tasks`), so a page viewing a node renders ONLY that node's accent from the first paint (no interim local/default color on dead render, connected mount, cross-LiveView navigation or node switch).
  It is keyed by the connection-target id ALONE (`nil` = local) — NOT `{node_id, node}` like the ActiveTasks hub — because the accent is a per-target CONFIG value that must hit the same entry across the pending→connected BEAM-node-atom flip.
  API: `get(node_id)` → `{:ok, accent} | :empty`, `put(node_id, accent)`, `reset/0` (test hygiene); every function `:ets.whereis`-guarded, single-object atomic ops, graceful pre-boot degradation.
  There is NO per-key invalidation, TTL or eviction: a warm remote entry is refreshed only when a connected remote re-resolution's async fetch succeeds.
  The LOCAL accent is never cached in production (no `nil`-key write outside tests) — it is re-resolved on each new socket mount / node-context change.
  Values are normalized names (`resolve_accent/1` runs before every write), and only the non-stale apply of a SUCCESSFUL async fetch writes, so a known warm value is never regressed.
- **Seed + attach** (`on_mount/4`): `assign_new(:accent_color, fn -> seed_accent(params["node"]) end)` — a synchronous cache read (never an RPC), so a warm remote/pending page's very first assign is already its own accent while cold/local pages fall back to `"blue"`.
  Then `attach_hook(:appearance_accent, :handle_params, &handle_params/3)` + `attach_hook(:appearance_accent, :handle_info, &handle_info/2)` on EVERY mount path (dead render AND connected — no desktop-mode gate; the async fetch itself is gated on `connected?` inside the interceptor).
  This is the codebase's FIRST `:handle_params` interceptor: no collision, attached hooks run before the LiveView's own `handle_params/3`, and the framework runs them on mount even for views with no own `handle_params` (e.g. WelcomeLive).
- **Node-aware resolution** happens in the `:handle_params` interceptor (which runs after mount on both the dead render and the connected mount, and on every push_patch/push_navigate); modes mirror `NodeAware.assign_node/2` — `{:local, nil}` / `{:pending, node_param}` / `{:remote, node_param, remote_node}`:
  - **Local node** (no `?node=`, `"local"`, or unknown id): SYNCHRONOUS `EvoGit.Config.resolve([:appearance, :accent_color])` — a cheap local file read, so the accent is correct on first paint (no flash).
  - **Remote node** (a connected remote target: `NodeContext.get_target/1` + `connection_status/1` `%{phase: :connected, node: binary}`): the cache is read SYNCHRONOUSLY FIRST (warm → assigned before the first paint; a cold first visit keeps the seed until the async result lands).
    On a connected socket the async fetch is ALWAYS spawned — it heals a cold cache AND refreshes a warm one, so a remote accent change propagates on the next page load: `Task.Supervisor.start_child(EvoDash.TaskSupervisor, ...)` calling `EvoDash.NodeContext.get_resolved_config(remote_node)` (the remote's FULL resolved config, the same RPC SettingsLive uses) → `{:ok, config}` → `accent_from_config/1` → `{:ok, accent}`; any error/exception at the async boundary (rescue with comment — the documented acceptable pattern) → `{:error, reason}`.
    The spawn captures pid + next `:accent_fetch_seq` BEFORE spawning and bumps the seq assign (latest-request-wins), mirroring `request_tasks_load/1` — NEVER an RPC on the render path.
  - **Pending target** (known but not connected): the target's warm cache value is preferred over the local accent (no local-color flash while it connects); a genuinely cold target falls back to the local accent (data still comes from the local node). Pending never spawns a fetch.
  - **Re-resolve trigger**: only when `params["node"]` OR the resolved node mode CHANGED since the last run (tracked in `:accent_node_param` / `:accent_node_mode`), so the initial mount, node switches and a pending→connected transition (NodeAware's `handle_connection_status/2` push_patch re-runs `handle_params` with the same `?node=` but a `{:remote, ...}` mode) all re-resolve while pagination/search push_patches pass through cheaply. Always returns `{:cont, socket}` — the page's own `handle_params` must run regardless.
  - Consequence: a config accent change (on disk or by another tab) is picked up only on the next NEW socket mount (cross-page `push_navigate`) or node-context change — a same-node `push_patch` of an already-mounted page never re-resolves the local accent, and no hook subscribes to a config-reload topic, so an open page never repaints on a config change.
  - **`handle_info` interceptor**: `{:appearance_accent_result, seq, node_param, {:ok, accent} | {:error, reason}}` → `{:halt, handle_accent_result(...)}`; the stale-guard drops the result (socket unchanged, cache untouched) when `seq` != `:accent_fetch_seq` or `node_param` != `:accent_node_param` (node switched mid-flight / newer fetch superseded). A matching `{:ok, accent}` assigns `:accent_color` (normalized via `resolve_accent/1`) AND writes the cache (`EvoDash.AccentCache.put(node_param, accent)` — one fetch serves all later loads); a matching `{:error, _}` is a NO-OP, because a transient RPC failure must never regress a known warm accent (or the seed) to the default. All other messages pass `{:cont, socket}`.
- **No PubSub subscription and no cache invalidation**: `on_mount` + the two interceptors suffice; `EvoDash.AccentCache` has exactly one production writer (the non-stale successful async apply) plus the test-only `reset/0`, and a warm entry heals only on the next mount / node re-resolution.
- **Pure test seams** (`@doc false`): `resolve_accent/1` (whitelist normalization — the `EvoGit.Config.Schema.Definitions.accent_palette/0` names pass, everything else → `"blue"`) and `accent_from_config/1` (`get_in(config, [:appearance, :accent_color])` → normalize; non-map → `"blue"`).
  Bare-socket unit tests drive `on_mount/4` / `handle_params/3` / `handle_info/2` and the pure helpers directly (local params resolve the local config, `"blue"` with no user config file — deterministic in the isolated test env); whole-page `live()` mounts assert `data-accent-color` on `#app-layout`.
  Remote-target tests save a target via `EvoGit.RemoteConnections.save/1` and register the suite-local fake `EvoDashWeb.AppearanceTest.ConnectionManager` (same idiom as `node_aware_test.exs`) in `EvoGit.RemoteConnection.Registry`; a fake whose `:node` is the LOCAL BEAM node makes the supervised fetch resolve the isolated local config (a deterministic SUCCESS path with no new seam), and a nonexistent node fails fast (`:noconnection` → no-op).

### `EvoDashWeb.LiveHooks.UpdateStatus` (`update_status.ex`)

Global on-mount hook bridging the Tauri updater hub (`EvoDash.UpdateStatus`, which broadcasts `{:update_status, state}` on `EvoGit.PubSub` topic `"updates"` from every `handle_cast`). The reference pattern for a global push-based hook:

- `on_mount/4`: computes `desktop? = UpdateStatus.desktop?()` and `os = EvoGit.Platform.os()` (`:linux | :macos | :windows | :unknown`), then sets three assigns on EVERY mount (dead render included, never gated on `connected?/1`): `@desktop?` (true only inside the Tauri shell), `@os` and `@update_status` via `initial_assign(desktop?, params["node"] != nil)` (the full `UpdateStatus.get()` state ONLY on desktop+local views, `nil` otherwise); finally calls `maybe_attach(desktop?)`.
- `@desktop?` + `@os` are the shell-chrome assigns: they gate the desktop-only custom title-bar strip rendered by `EvoDashWeb.Layouts` (`Layouts.app`), and a render that never runs this hook falls back to the safe defaults `false` / `:unknown`.
- `maybe_attach/2`: when desktop AND `connected?(socket)` → `Phoenix.PubSub.subscribe(EvoGit.PubSub, "updates")` + `attach_hook(:update_status, :handle_info, &handle_info/2)` + `attach_hook(:update_status, :handle_event, &handle_event/3)`. The dead render skips (mirrors NodeAware); non-desktop is a dormant no-op.
- `handle_info` interceptor: `{:update_status, state}` → `{:halt, assign(socket, :update_status, state)}` (attached hooks run BEFORE the LiveView's own `handle_info`); other messages pass `{:cont, socket}`. The broadcast assign is UNCONDITIONAL — only the INITIAL seed is hidden on remote views.
- `handle_event` interceptor: consumes the four JS-hook result events (`update_check_result`, `update_download_result`, `update_apply_confirmed`, `update_apply_failed`) with `{:halt, socket}` so no page sees unhandled-pushEvent warnings; everything else passes `{:cont, socket}`. Check results may auto-request a download via `push_event`, and `update_apply_confirmed` stops the backend through the shared `:evo_dash, :desktop_quit_stop_fun` config seam (default `DesktopQuit.default_stop/0`).
- Because the hook is registered globally, every page receives broadcasts; the shared layout renders the System-nav notification dot from `@update_status` for phases `:available` / `:ready`.

### `EvoDashWeb.LiveHooks.DesktopQuit` (`desktop_quit.ex`)

On-mount hook for the Tauri desktop tray "Quit Genesis" confirm dialog. No subscriptions, no timers, no polling. Seeds `@desktop_quit_confirm` (`false`) and attaches a `:handle_event` interceptor consuming three tray-quit events:

- `desktop_quit_requested` → `{:halt, assign(:desktop_quit_confirm, true)}`. The shared app layout (`EvoDashWeb.Layouts.app`, which every page renders through) shows a warning confirm dialog whenever the assign is true, so the dialog works on ANY page. Its Quit button is the `DesktopQuitConfirm` JS hook (`assets/js/hooks/desktop_quit.js`), which first invokes the Tauri `begin_quit` command (the shell sets its intentional-shutdown flag so its watchdog won't restart the backend) and then pushes `desktop_quit_confirmed`.
- `desktop_quit_cancelled` → assign false + push `"desktop_quit_closed"`.
- `desktop_quit_confirmed` → stop via the `:evo_dash, :desktop_quit_stop_fun` config seam (default `default_stop/0` = spawn + 150 ms delay + `System.stop/0`, so tests inject a fake and the REAL `System.stop/0` never runs in the test VM), assign false + push `"desktop_quit_closed"`.

Handlers are idempotent (`requested` always assigns true, `cancelled` assigns false), and both cancel and confirm push `"desktop_quit_closed"` via `Phoenix.LiveView.push_event/3` to re-arm the JS latch.
No remote-node branch: the tray event only comes from the desktop shell, whose webview serves the LOCAL dashboard VM; outside the Tauri shell the JS listener never fires and the hook stays dormant.

**Delivery contract (latch + dedup + retry + reconnect re-push)**: the JS hook (`assets/js/hooks/desktop_quit.js`) latches every Tauri `quit-requested` event into `_quitPending`, dedups while a quit awaits delivery or the dialog is open, and retries the `desktop_quit_requested` push on rejection (1 s `setTimeout`) plus once more from `reconnected()` when the LiveSocket re-establishes.
The latch exists because `pushEvent` is NOT buffered: while the window sits hidden in the tray, the client-side heartbeat kills the socket and phoenix.js suspends reconnects while the page is hidden (`pageHidden`, resumed only on window show via `visibilitychange`), so `pushHookEvent` rejects with "unable to push hook event. LiveView not connected".
Rust emits `quit-requested` ONCE right after show+focus — i.e. exactly inside that reconnect window (WS open + channel join + server mount + full re-render) — so the latch IS the delivery guarantee.
The latch is released ONLY when the server pushes `desktop_quit_closed` (cancel and confirm handlers); a stale latch would silently dedup every later tray quit.
`reconnected()` fires only when the hook was marked disconnected (socket-error/heartbeat-timeout, the primary scenario — the hook is NOT re-mounted on reconnect, so `mounted()` does not re-run and the Tauri listener survives). Server-side LiveView has NO heartbeat-based socket close — liveness is purely client-side.
Tests (`test/evo_dash_web/live_hooks/desktop_quit_test.exs`) are server-side only (`render_click` + `assert_push_event`) — they pin the `desktop_quit_closed` re-arm contract, idempotency and re-open behaviour, but cannot exercise the JS-side drop/retry.

**No timeout-based force-quit**: the hook handles only quit-requested delivery/latching + the `begin_quit` confirm. There is NO liveness-heartbeat/keeper mechanism and NO guaranteed-exit timer — tray Quit with a healthy backend waits indefinitely for the user's confirmation. The only immediate quit is the backend-already-down path, where no dashboard exists to confirm with and no tasks can be running.

### `EvoDashWeb.LiveHooks.Guide` (`guide.ex`)

Global on-mount hook bridging the core's `guide_user` tool broadcasts to the floating "Genesis Guide" panel in `EvoDashWeb.Layouts.app` (registered LAST in the `live_view/0` macro, after `UpdateStatus`). It only maintains `@guide`; every live page passes `guide={@guide}` through to the layout.

- **PubSub contract**: subscribes to `EvoGit.PubSub` topic `"guides"` on the connected mount only (`maybe_attach/1`, dead-render skip); message shape `{:guide_updated, guide_id, %{message: String.t(), page: String.t() | nil, selector: String.t() | nil, dismissible: boolean}, node()}`.
- **Node filtering**: the attached `handle_info/2` drops foreign-node broadcasts FIRST via the pure `relevant?/2` wrapper over `NodeAware.event_from_current_node?/2` — a guide broadcast on a remote node only surfaces while that node is being viewed.
- **Client-id retention**: `on_mount/4` seeds `@guide` via `assign_new(:guide, fn -> stored_guide(socket) end)` (nil-safe default). Retention is a `:persistent_term` store keyed by a per-tab `guide_client_id` that the `Guide` JS hook (`assets/js/hooks/guide.js`) generates once per page load (sessionStorage-backed) and passes in the LiveSocket connect params (`assets/js/app.js`), read via `client_id/1` from `socket.private[:connect_params]["guide_client_id"]` (atom-key fallback tolerated; nil when absent, e.g. dead render/bare test sockets). `handle_info` persists every accepted guide via `store_guide/2`; because `push_navigate` keeps the same WebSocket connection (and thus the same client id), the destination mount restores both the panel and the highlight.
- **`page` field → user-click "Go" link (NOT auto-navigation)**: the hook itself never navigates. The ONLY consumer of `guide.page` is `Layouts.app`, which renders a `.link navigate={with_node_param(@guide.page, @current_node_id)}` "Go" button when it is a non-nil binary; nothing auto-redirects on a guide broadcast, and the JS hook (`assets/js/hooks/guide.js`) handles only `guide_highlight` / `guide_cleared` (scroll + temporary CSS class — no `location`/history change anywhere). The agent can *offer* a page jump via `guide_user ... page=/path` but cannot force the browser to navigate.
- **Highlight**: when `guide.selector` is a non-nil binary the hook pushes `"guide_highlight"` (`%{selector: selector}`) via `push_event/3`, consumed by the `Guide` JS hook, which re-applies it from its module-level store on navigation.
- **Dismissal**: `handle_event("guide_dismissed", ...)` clears BOTH the `:guide` assign and the retention store (`clear_guide/2` — `:persistent_term.erase` on the client-id key) AND pushes `"guide_cleared"` (`%{}`) so the JS hook drops its highlight store (without it a stale highlight would re-apply after a later navigation), all with `{:halt, socket}`; all other events pass through `{:cont, socket}`.
- **Pure helpers** (`@doc false`, unit-test seams): `relevant?/2` (node-filter decision) and `normalize_guide/2` (defensive normalizer tolerant of atom- AND string-keyed payloads: `message` → binary or `""`, `page` / `selector` → binary or nil, `dismissible` → boolean defaulting to `false`; never raises). Pinned by `test/evo_dash_web/live_hooks/guide_pure_test.exs`, with hook behaviour in `guide_test.exs`.

### Hook registration, process lifetime & reconnection

- **Registration**: all six hooks are registered via `on_mount` in the shared `live_view/0` macro (`apps/evo_dash/lib/evo_dash_web.ex:52-57`) — SetLocale → NodeAware → Appearance → DesktopQuit → UpdateStatus → Guide.
- **Process lifetime**: one LiveView process per connected page session. `on_mount` runs TWICE per page load: the dead render inside the initial HTTP request process (`connected?/1` false → NO PubSub subscriptions, though interceptor attaches and assign seeds still apply) and the connected mount in the NEW LiveView process (`connected?/1` true → subscribe + initial loads). Subscriptions are per-process and die with it (Phoenix PubSub auto-cleans); nothing re-subscribes within a process.
- **Navigation**: `push_patch` (palette/pagination/node switches) re-runs `handle_params/3` on the SAME process — no re-subscription, and `assign_node/2`'s dedup prevents redundant sidebar reloads. `push_navigate` to a DIFFERENT LiveView module (all dashboard routes are distinct modules) spawns a NEW process → full re-mount → re-subscribe; `push_navigate` to the same module keeps the process.
- **Disconnect/reconnect**: on socket close the channel stops the LiveView process; reconnect mounts a new process, re-seeds the exact available sidebar scope and performs one catch-up fetch without replay or polling, while UpdateStatus re-reads its hub.

## Constraints

- Use `assign_new/3` for defaults, not for authoritative replacement of rows on an Active Tasks scope change.
- Domain logic is delegated to `EvoDash.NodeContext` — hooks are thin wrappers.
- Safe fallbacks everywhere: locale defaults to `"en"`, node resolution falls back to `:local` on all failure paths, node name falls back to "Local".
- **Task reload debounce**: `handle_task_info/2` NEVER reloads synchronously — always `debounce_task_reload/1` → `:node_aware_reload_tasks` (300 ms trailing-edge) → `reload_tasks/1`. LiveViews doing custom reloads must call `clear_task_reload_pending/1` afterwards so the next broadcast can schedule a fresh reload. The same debounced message also refreshes the Conversations list (the attached hook returns `{:cont, SessionList.refresh(socket)}`), so the page's own task reload and the Conversations load both run.
- **Sidebar dedup**: `:tasks_node_loaded` records the resolved node identity and `:active_tasks_seed` records which scope owns the displayed task rows; `SessionList` has its own scope guard.
- **Statuses-filtered sidebar fetch**: use `EvoGit.TaskRegistry.list_tasks_summary/1` and `EvoDash.NodeContext.list_tasks_summary/2` (via `EvoGit.RemoteNode.list_tasks_summary/2` → `EvoGit.AgentScheduler.RemoteAPI.list_tasks_summary/1`; statuses IN pushed down to SQL). Do NOT revert to unfiltered `/0`/`/1` calls — skipping finished rows in SQL is the whole point.
- **The hook NEVER blocks a LiveView on a store/RPC call**: every loader is spawned on the sidebar task supervisor (`EvoDash.Seam.get(:node_aware_task_supervisor, EvoDash.TaskSupervisor)` — default-inert, chain-scoped so a test can pin a failed spawn) with the spawn itself wrapped in `EvoDash.SafeCall`, and every blocking call inside it runs in `EvoDash.SafeCall.run/1`, so the spawned task always sends a `{:ok, ...} | {:error, reason}` result and can never die silently. Never add a bare `try/rescue`-only boundary around a `GenServer.call`/`:erpc` call here — a call timeout is an EXIT that `rescue` cannot catch.
- **A loader request is never left UNSETTLED (it settles at least once — zero is impossible)**: the spawn is re-attempted ONCE immediately (a transient `:noproc`/timeout on the SHARED supervisor is the recoverable case), and when both attempts fail the caller settles the request itself with `{:node_aware_active_tasks, seq, node_id, node, {:error, {:spawn_failed, reason}}}` (or `{:node_aware_remote_context, seq, node_id, node, {:error, {:spawn_failed, reason}}}` for the node-context load) plus one `Logger.warning` naming the operation, seq and reason — the stale-guarded handler then keeps the last-known state exactly like any other failed load. Never drop a request silently: a caller waiting for a result that can never arrive has no way to tell a lost load from a slow one.
- **Exactly-once is NOT promised**: a first `Task.Supervisor.start_child/2` call that TIMED OUT may still have started its child (a `GenServer.call` timeout does not cancel the request), so a timed-out-then-retried spawn can deliver TWO identical results for one `seq` — the stale guard applies the duplicate idempotently (same node context, same read), which is why no de-duplication bookkeeping is needed.
- **Sidebar loads are ALWAYS async**: `load_running_and_pending_tasks/1`, `assign_active_tasks/1` and `reload_tasks/1` MUST go through the private `request_tasks_load/1` spawner (supervised fetch, `:tasks_load_seq` bump, socket returned unchanged). Do NOT reintroduce synchronous fetch/assign — a remote `:erpc` fetch can block the LiveView for up to 30 s. The result message is `{:node_aware_active_tasks, seq, node_id, node, {:ok, {running, pending}} | {:error, reason} | {:error, {:spawn_failed, reason}}}`; never change its shape without updating the attached `handle_info/2` hook and the `handle_tasks_result/2` stale-guard. The Conversations load follows the same async rule: `SessionList.sync_context/1` and `refresh/1` own the spawn and `{{:session_list_loaded, seq, node}, result}` is consumed only by the attached hook via `SessionList.applied/4`.
- **Loading/pending flags always clear**: `:tasks_reload_pending` clears on EVERY applied sidebar outcome (`{:ok, _}` and every `{:error, _}`, the settle-on-spawn-failure `{:error, {:spawn_failed, _}}` included); an in-flight result for a superseded `seq`/node context leaves the flag to the newer request. A flag that can stick would wedge every later debounced reload.
- **Errors keep the last-known state**: an `{:error, reason}` sidebar result or node-context result NEVER wipes `:running_tasks` / `:pending_tasks`, the hub, `@remote_targets` or `@connection_statuses`.
- The attached `handle_info/2` hook consumes all three async result tags before page handlers; Active Tasks uses scope and sequence, remote context uses sequence only, and `SessionList.applied/4` uses its own scope and sequence checks.
- **Dead renders** seed node bookkeeping from cache and never run the task loader; the inline requested-target resolution may still call `get_target/1` and `connection_status/1` through `SafeCall`.
- **Refresh only retains same-scope list content**; a scope change uses the new snapshot or empty lists before a task result can arrive.
- **Sanitize at both task sidebar boundaries**: only sanitized hub reads and async payloads should populate `:running_tasks` and `:pending_tasks`.
- **LiveView pages do NOT need to change**: the attached `:handle_info` hook consumes the loader result messages (`{:halt, socket}`) and returns `{:cont, socket}` for every other message — including `:node_aware_reload_tasks`, whose clause only prefixes the Conversations load. LiveViews keep calling `load_running_and_pending_tasks/1` / `assign_active_tasks/1` / `reload_tasks/1` exactly as before.

<!-- genesis:local -->

## Known Issues

- **Narrow re-warm race on review actions (local only, largely theoretical)**: between a review action's `invalidate/2` and the destination mount's hub read, a PRE-action sidebar-fetch result delivered to the still-shutting-down review LiveView could re-warm the hub key with stale data. It requires (a) a sidebar fetch already in flight at the click moment, (b) its pre-action result landing while the navigating review process still lives and its stale-guard still matches, and (c) a LOCAL destination (remote destinations self-heal via `assign_node`'s reload, and a local destination's unconditional mount fetch corrects the lists right after the first paint). Local queries are ~ms, so the overlap is extremely narrow, and the acting LiveView cannot order another process's hub write — deliberately not fixed with tombstone/version machinery. The stale sidebar self-corrects on the next task broadcast or the destination mount's own fetch.
- **A dead store / unreachable remote node can degrade silently**: guarded loader exits become `{:error, reason}` and retain same-scope rows, but `NodeContext.list_tasks_summary/2` currently returns `[]` on RPC failure, indistinguishable from a successful empty remote result.
- **The sidebar summary fetch is unbounded in row count**: the statuses filter includes all `:completed` summaries, and `partition_active_tasks/1` performs review filtering after the read.
- **Most `handle_connection_status/2` broadcasts refresh `@connection_statuses` synchronously**: non-bootstrap updates call the guarded `NodeContext.connection_status/0`, plus `remote_status/1` for the viewed node, in the LiveView process.

## Test Strategy (async sidebar load)

`test/evo_dash_web/live_hooks/node_aware_test.exs` is unit-style with bare `%Phoenix.LiveView.Socket{}`s and **resets the shared `EvoDash.ActiveTasks` hub per test in setup** (`EvoDash.ActiveTasks.reset()` — the canonical idiom; the hub is a boot-created named public ETS table owned by the long-lived `EvoDash.Application` process, alive for the whole `mix test` run with a `{nil, node()}` local key shared across ALL suites; reads/writes are direct `:ets` operations, no GenServer).
Boot-shaped sockets exercise the synchronous hub seed on both mount paths; their `transport_pid` distinguishes a dead render from a connected catch-up load.
The spawned task reports to the test process, so assert `{:node_aware_active_tasks, seq, node_id, node, result}` and check the synchronous seed separately from the async result; absence can also be verified from an unchanged load sequence.
A POSITIVE result assertion waits on the exact payload with the file's `@sidebar_await_budget_ms` (30 000 ms) after `NodeAwareRunWideTest.await_sidebar_result/0` — the child-exit witness is the fast path, never the sole proof, because an unspawned load has no child to await.
The connected mount also emits ONE `{:node_aware_remote_context, seq, node_id, node, {:ok, {targets, statuses}} | {:error, reason}}` message per mount — assert/receive it alongside the sidebar message, and drive `handle_remote_context_result/2` directly for the seq-guard/apply cases (mirroring the `handle_tasks_result/2` seam tests).
The warm-hub staleness-catch-up regression mounts `on_mount` with a hub snapshot showing a task as `:running` and asserts the fetch still fires and the fresh (empty) result heals both the assigns and the hub.
The **stale-guard** is tested via the public `handle_tasks_result/2` seam (node mismatch dropped, outdated seq dropped, matching case assigns + hub write, stale results leave the hub unwritten); **node-switch dedup** by calling `assign_node/2` twice with the same context and `refute_receive`-ing a second spawn; **exit safety** by exercising the pure seams (an `{:error, reason}` result clears `:tasks_reload_pending` while leaving both lists and the hub untouched, and an `{:error, reason}` node-context result leaves `@remote_targets` / `@connection_statuses` untouched).
A connected LOCAL mount additionally spawns the Conversations load (`SessionList.spawn_load/2`), whose nested-tag report lands in the same captured pid's mailbox; the `SessionList` pure suite (`test/evo_dash_web/live/home_live/session_list_test.exs`) covers the `spawn_load/2` seq/loading bump and the `applied/4` seq + node stale guards.

