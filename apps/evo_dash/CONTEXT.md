---
skill:
  - ui-density
---
# EvoDash — Phoenix LiveView Dashboard

## Intent

EvoDash is the web dashboard of the EvoGit umbrella: a real-time Phoenix LiveView interface to launch and monitor tasks (genesis / evolve), inspect the agent tree, review results and edit scheduler, user and per-workspace settings.
A WORKSPACE groups one or more projects (`docs/workspace-model.md`): one `vct:///workspaces/<slug>` point whose SLUG is editable, one editable display name, an optional description and an ORDERED list of member git repositories (the projects) executed as ONE agent scope.
The palette lists WORKSPACES ONLY; opening an OS path activates (finding or creating) the workspace that owns that repository, which then becomes the single active workspace and the task/session admission value.
Phoenix 1.8 umbrella child app (`:evo_dash`) depending on sibling `:evo_git`.

## Routing Table

- **UI density & typography** — ONE comfortable scale on every surface: type ladder `text-2xs`/`xs`/`sm`/`base`/`lg`/`xl` = 12/13/14/15/17/20 px with a 12 px floor (arbitrary `text-[11px]`-style sizes banned), controls 40/32/24 px, rows 36/40/48 px, cards `p-4`, page gutters `px-4 sm:px-5 lg:px-6`, coarse pointers get 44 px targets + 16 px inputs, and a list panel is a flex column whose LIST scrolls → tokens `assets/css/density.css` + `../docs/ui-density.md` + skill `ui-density`; per-page `live/CONTEXT.md`, per-component `components/CONTEXT.md`, CSS `assets/css/CONTEXT.md`
- **In-shell height contract** — the SHELL owns the viewport height (`body`/`#app-layout` `h-dvh`: `#desktop-titlebar` over `#shell-row`, which holds `#sidebar`, `#workbench-left-resize` and `.workbench-main`) and no page measures itself against the viewport: `main#main-content` takes `.shell-fill` (`height: 100%; min-height: 0`), its children bound with `flex: 1 1 0; min-height: 0`, in-shell `100vh`/`100dvh` heights are forbidden, `max-height` caps are allowed, and a chrome-aware cap uses `--shell-topbar-h`; top-layer surfaces (`<dialog>`/`.modal`/`.modal-box`, `position: fixed` popovers, `.workbench-window*`) legitimately keep viewport units → `assets/css/CONTEXT.md` (§ In-shell height contract), `components/layouts/CONTEXT.md`, pinned by `assets/css/layout_contract.test.cjs` + `test/evo_dash_web/live/layout_height_contract_test.exs`
- **Desktop title bar (Tauri shell only)** — `EvoDashWeb.DesktopTitlebar.titlebar/1` renders `#desktop-titlebar` as the FIRST child of `#app-layout` only when the `:desktop?` assign is true, carrying the shared brand and minimize/maximize/close on EVERY OS except macOS; the shell keeps native OS decorations until the strip's hook invokes `set_custom_titlebar {active: true}` (and `{active: false}` on `pagehide`/`beforeunload`/`teardown`), that hook alone owns drag/double-click-maximize/close-to-tray, and `--shell-titlebar-h` is `0px` in a browser → `components/CONTEXT.md`, `components/layouts/CONTEXT.md`, `assets/css/CONTEXT.md`, `assets/js/hooks/CONTEXT.md`
- `./assets/` → JS/CSS/vendor assets; ONE module per JS hook, registered BY NAME in `assets/js/app.js`'s `hooks:` map; pure hook logic is pinned by Node tests (`node --test apps/evo_dash/assets/js/*.test.cjs apps/evo_dash/assets/js/hooks/*.test.cjs apps/evo_dash/assets/css/*.test.cjs`, never part of `mix test`) — `assets/CONTEXT.md`, `assets/js/hooks/CONTEXT.md`
- `./lib/evo_dash/` → domain: `Application`, `NodeContext`, `ChatHistory`, `DirectoryPicker` (+ `Wx` seam), `ProjectGit`, `ProjectDirectories`, `WorkbenchSidebarCache`, `MCP.*`, `UpdateStatus`, `DesktopLifetime`, `ConnectionDiagnostics`, `ChatGPTLogin` + `chatgpt_login/`, `ConnectCLI` + `connect_cli/`, `AttachedFile`, `MarkdownRender`, `SettingsUtils`, `SafeCall` — `lib/evo_dash/CONTEXT.md`
- `./lib/evo_dash_web/` → endpoint, router, the `live_view/0` macro (6 on-mount hooks), Gettext, `Helpers`, Telemetry — `lib/evo_dash_web/CONTEXT.md`
- `./lib/evo_dash_web/live/` → LiveView pages + `DraftScope`/`LLMSelection` + the `projects_live/`, `home_live/`, `tasks_live/`, `agents_live/`, `review_live/`, `system_live/`, `settings_live/`, `welcome_live/`, `processes_live/` support trees — `live/CONTEXT.md`
- `./lib/evo_dash_web/live_hooks/` → on-mount hooks in registration order `set_locale`, `node_aware`, `appearance`, `desktop_quit`, `update_status`, `guide` (Guide LAST); `NodeAware` also owns the sidebar Conversations load — `live_hooks/CONTEXT.md`
- `./lib/evo_dash_web/components/` → `core_components`, `project_components` (+ `Palette`/`ProjectSettings`/`Workspace`), `composer_components`, `task_form_components`, `task_options_components`, `github_components`, `task_card_components` (+ `result_render`/`repos`/`options`/`archive`/`errors`/`session`/`workspace`), `archive_components`, `review_components` (+ `repo_cards`/`header`/`actions`/`diff_viewer`/`stats`), `agents_components`, `settings_components` (+ `provider_profiles/`), `process_components`, `remote_gate_components`, `workspace_facts` (the ONE workspace-fact reader), `workbench_*`, `project_window`, `desktop_titlebar`, `skeleton`, `usage_format`, `layouts` — `components/CONTEXT.md`
- `./lib/evo_dash_web/llm_setup/` → shared wizard foundation behind `/welcome` and Settings (`Wizard`, `Reasoning`, `Identity`, `Schedule`, `ChatGPTSignIn`) — `lib/evo_dash_web/llm_setup/CONTEXT.md`
- `./lib/evo_dash_web/controllers/` → `task_export_controller.ex`, `health_controller.ex`, `server_status_controller.ex`, `redirect_controller.ex` (legacy `/help` → `/assistant`), error handlers — `controllers/CONTEXT.md`
- `./test/` → ExUnit suite — `test/CONTEXT.md`

## API Surface

### Core Modules

| Module | Purpose (detail → child CONTEXT.md) |
|--------|-------------------------------------|
| `EvoDash.Application` | OTP supervisor (`:one_for_one`, 10 restarts / 60 s): creates the `:evo_dash_active_tasks`/`:evo_dash_accent_cache` ETS tables, attaches `ConnectionDiagnostics` (non-fatal, not a child), then Telemetry → `PubSub` → `TaskSupervisor` → `ChatHistory` → `DirectoryPicker` → `UpdateStatus` → `EvoDashWeb.Endpoint`, appending `DesktopLifetime` only when BOTH `EVOGIT_DESKTOP=1` and `EVOGIT_LIFETIME_PORT` are set. → `lib/evo_dash/CONTEXT.md` |
| `EvoDash.NodeContext` | The ONE web-layer boundary: `EvoGit.RemoteConnections`/`RemoteConnection` plus cross-node `:erpc` helpers for every task, config, VCT/workspace, review, custom-agent/tool, process, system-control and approval read/write (local in-BEAM direct, remote via `call_remote`, all VCT calls wrapped in `EvoDash.VCTScope.scoped/1`); sessions (`start_session/2`, `send_session_message/4`, `close_session/3`, `await_close/3`, `list_awaiting_input/1`) pass envelopes through VERBATIM and degrade to `[]`/`{:error, reason}`; `list_processes/2`/`get_process/2`/`process_stats/2`/`process_control/4` are LOCAL-FIRST. → `lib/evo_dash/CONTEXT.md` |
| `EvoDash.DirectoryPicker` | GenServer serializing native directory/file dialogs (`osascript` / `zenity` / PowerShell, `:wx` fallback); never raises, injectable via `config :evo_dash, :directory_picker_wx`. → `lib/evo_dash/CONTEXT.md` |
| `EvoDash.UpdateStatus` | Auto-update state hub — single source of truth for Tauri-updater UI state, broadcasting every transition on `"updates"`. → `lib/evo_dash/CONTEXT.md` |
| `EvoDash.DesktopLifetime` | Tauri-shell lifetime watcher (TCP pipe): only a GENUINE peer close (`{:error, :closed}`) stops the VM; other recv errors retry boundedly. → `lib/evo_dash/CONTEXT.md` |
| `EvoDashWeb.Endpoint` / `EvoDashWeb.Router` | Phoenix endpoint (LiveView socket, static files, Plug pipeline) + the §Routes table; `/dashboard` is a full-bleed LiveDashboard iframe, the real dashboard at `/phoenix/dashboard`. |
| `EvoDashWeb.Helpers` | Shared UI utilities (status badges, datetime, icons, modals, `truncate_string/2`, `with_node_param/2`, `blob_preview/2`, `list_preview/2`, `tip/1`, `cost_estimate_notice/1`) + legacy tool-call display helpers (do not remove). |
| `EvoGit.Store` / `EvoGit.TaskRegistry` | evo_git-owned persistence (SQLite store + lease/heartbeat registry) — the dashboard consumes, owns none. → `apps/evo_git/CONTEXT.md` |

### Routes

| Route | Handler | Purpose |
|-------|---------|---------|
| `GET /` | `ProjectsLive :index` | Projects page (same LiveView/action as `/projects`) |
| `GET /projects` | `ProjectsLive :index` | Workspace palette, project overview and New Task composer |
| `GET /projects/settings` | `ProjectsLive :settings` | Workspace Settings (editable display name, slug and description, ordered members, primary-repository configuration), scoped by `?project=<point>&node=<target>` |
| `GET /assistant` | `HomeLive :index` | Genesis Assistant (`?session=<agent_id>`, `:reflect` fallback) |
| `GET /help` | `RedirectController :assistant` | Legacy 302 to `/assistant`, query string preserved |
| `GET /welcome` | `WelcomeLive :index` | Local-only six-step provider onboarding |
| `GET /welcome/complete` | `WelcomeCompleteLive :index` | Example objective + "Go to Dashboard" |
| `GET /tasks` | `TasksLive :index` | Task history — filters, search, pagination, expandable cards, cancel/force-kill |
| `GET /agents` | `AgentsLive :index` | Agent tree / commit graph and detail; `?task=<id>` focuses one task on the viewed node |
| `GET /processes` | `ProcessesLive :index` | Managed-process inspector, control log, pause/resume, terminate/kill |
| `GET /settings` | `SettingsLive :index` | Config GUI editor (LLM, User, Scheduler, Sandbox, Evolution, Truncation, Task History, Agents, Remote Connections) |
| `GET /system` | `SystemLive :index` | Software Update card, Self-Check, scheduler charts, System Controls |
| `GET /review/:task_id` | `ReviewLive :show` | Code review — diffs, merge/reject/resume, GitHub PR, Extract Skills |
| `GET /review/:task_id/commit/:commit_sha` | `ReviewLive :commit` | Single-commit inspection |
| `GET /tasks/:task_id/export` | `TaskExportController :export` | Streamed node-aware JSON archive export |
| `GET /health` | `HealthController :index` | Unauthenticated probe OUTSIDE every pipeline — `200` JSON `{"status":"ok","version":"<vsn>","uptime_ms":<integer>}`; polled by `genesis status` and the desktop shell |
| `GET /server/status` | `ServerStatusController :index` | Unauthenticated probe OUTSIDE every pipeline — `200` JSON `{"status":"ok","version":"<evo_git vsn>","active_tasks":<integer>}`, live task ids only (`-1` on read failure), the CLI self-updater's idle gate; busy set exactly `[:running, :pending, :finalizing, :cancelling, :pausing]` |
| `GET /dashboard` | `ProjectsLive :system_dashboard` | Full-bleed LiveDashboard iframe (no header chrome) |
| `GET /phoenix/dashboard` | `Phoenix.LiveDashboard` | Built-in metrics/telemetry dashboard |

### Workbench chrome & draft scope

The document mounts `WorkbenchShell` as an independent LiveView alongside the replaceable routed page, so same-session navigation keeps the sidebar, tab rail and their hooks in place.
Routed page metadata binds node and workspace scope to the shell through `LiveHooks.WorkbenchPage`; the shell reuses the page's sidebar data without a duplicate load.
The sidebar owns the Recent workspaces list and offers node-preserving Workspace Settings links; Workspace Settings has a distinct workspace/node-scoped tab and patches from ProjectsLive, while New Task and New Conversation keep independent drafts.
The top bar has only the History panel and Git integration as workspace tools, subject to their workspace and checkout availability; the right dock, windows and resize contracts are documented in `lib/evo_dash_web/components/CONTEXT.md`, `assets/css/CONTEXT.md` and `assets/js/hooks/CONTEXT.md`.
`EvoDashWeb.DraftScope` (`live/draft_scope.ex`) is the ONE draft-scope identity — `{node, token}` keys where the token is the workspace point, else the repository point, else the raw absolute OS path (never `Path.expand`ed); `path/1` stays OS-only (nil for a `vct:`-only selection) and `exec_path/1` — the workspace point for a workspace — is the value task admission, interactive-session start and `link_project` take, so no `vct:` value ever reaches a File/git/project-config read → `live/CONTEXT.md` (§ Draft scope identity).

### Canonical LLM Provider Profiles & Selection

Canonical config is `llm.providers` + `llm.default_provider_profile` (never a flat `llm.models` editor); the identity/selection split, reasoning ladder, provider-derived `id`/`name`, `config_opts/1` push contract and the SIWC flow belong to the root `./CONTEXT.md` provider-profile bullets and `docs/llm-oauth.md`.
`LLMSelection` (`live/llm_selection.ex`) is the dashboard's ONE boundary over core `Schema.provider_profiles/1`, `model_selections/1` and `resolve_model_spec/2`, driving the fused `LLMSelectionComponents` capsule (model + effort, provider drill row, ordered effort stops).
Picker state holds only string-keyed `provider_profile_id`, `model` and optional `reasoning_effort` (nil = node default, `%{}` = explicit Auto); reconciliation falls back for stale saved choices but launch validation REJECTS invalid explicit selections; explicit choices emit `:model_spec` + `model_id_locked: true` and Auto removes both; a pending/disconnected remote target never borrows local models or credentials.
OAuth belongs to the profile (`auth_mode`, optional `oauth_file`), `AuthStatus` loads credential status off-process behind node/sequence guards, and in-app Sign in with ChatGPT is LOCAL-node only with a manual paste-the-redirect-URL fallback on every waiting panel → `live/settings_live/CONTEXT.md`, `components/settings_components/CONTEXT.md`, `lib/evo_dash_web/llm_setup/CONTEXT.md`, `live/welcome_live/CONTEXT.md`, `live/projects_live/CONTEXT.md`, `live/home_live/CONTEXT.md`.

### Custom Tools (Settings → Agents)

LLM-callable tools drop as `.ex`/`.exs`/`.beam` into `<config_dir>/tools/` (per node; core `apps/evo_git/lib/evo_git/custom_tools/CONTEXT.md`) and are opt-in via a custom agent's `tools` whitelist, surfaced in Settings `:agents`.
`NodeContext.custom_tools_status/1` passes the core status through VERBATIM, `SettingsLive.NodeData` is the sole normalizer, the refresh runs node-stale-guarded in `EvoDash.TaskSupervisor` (no polling), and `CustomToolsPanel` is a read-only card whose names `custom_agents_editor/1` renders alias-aware via `EvoGit.Agent.ToolNames` → `lib/evo_dash/CONTEXT.md`, `live/settings_live/CONTEXT.md`, `components/settings_components/CONTEXT.md`.

### SSH Remote Development — Node-Aware Dashboard

A remote headless daemon (one `genesis_server` per host, node `genesis_remote_<target_id>@127.0.0.1`, distribution enabled by `<launcher> remote start`) is reached over Erlang distribution through an SSH tunnel by `NodeContext`, `LiveHooks.NodeAware` (`?node=` resolution, connection status) and `NodeSelectorComponent`; nav links carry `?node=<target_id>` (`with_node_param/2` appends with `?`), every load goes through `NodeContext` off the LiveView process, and evo_dash owns no SQLite/Ecto/xqlite and has ZERO `EvoGit.Store` references in production code.
There is no polling: UI updates are push-based via `EvoGit.PubSub`. Inventory: `lib/evo_dash/CONTEXT.md`, `live/CONTEXT.md`, `live_hooks/CONTEXT.md`, `lib/evo_dash_web/CONTEXT.md` ("SSH Remote UX").

### Push-based event contract (node-identity PubSub)

`:evo_git` broadcasts on `EvoGit.PubSub`; every event carries the **publisher's BEAM node atom** and only a matching viewed node updates the UI (`NodeAware.event_from_current_node?/2`), task events flowing through `NodeAware.handle_task_info/2` (300 ms trailing debounce → `:node_aware_reload_tasks`). Event SHAPES are stated ONCE in the root `./CONTEXT.md` table; the dashboard's consumers:

- `"tasks"` — `{:task_updated, task_id, status, node}` (here also `:awaiting_input`/`:pausing`/`:paused`; `nil` for review-only mutations) and `{:task_deleted, task_id, node}` → NodeAware, TasksLive, ProjectsLive, ReviewLive, AgentsLive, SettingsLive, SystemLive.
- `"agents"` — `changed_fields` is a KEYWORD LIST (never `:context`; `:message_count` when context changed) → AgentsLive; HomeLive (fallback refetch only).
- `"agent:<id>"` — coalesced ~75 ms, no replay buffer, no node tag → HomeLive, whose watched `/assistant?session=<id>` page subscribes in its own process and drops `seq <= snapshot.seq`.
- `"system"` — every 3 s; `llm_slots` keyed by ACCOUNT id (`%{}` when the scheduler is dead) plus OPTIONAL `llm_pools` labels read defensively → SystemLive charts (ring buffer, cap 60).
- `"processes"` — node LAST, with `{:process_sample, …}` every 3 s → ProcessesLive, node-filtered, no polling.
- `"scheduler_config"` → SettingsLive, SystemLive (node-filtered → async reloads); `"vct"` → ProjectsLive; `"guides"` → `LiveHooks.Guide`; `"updates"` → UpdateStatus hook + SystemLive.

Subscriber specifics: `lib/evo_dash/CONTEXT.md` (§ PubSub Topics), `live/system_live/CONTEXT.md`, `live_hooks/CONTEXT.md`.

### Managed processes

`/processes` is ONE async full-list load via `NodeContext.list_processes/2`, then push-updated from `"processes"`: live/finished/all tabs (default live), kind search, `agent_id`/`task_id` URL filters, reason-REQUIRED Terminate/Kill.
`%Execution{}` carries `runtime` (`:foreground | :background`) and `backend` (`:builtin | :systemd | :bwrap | :sandbox_exec | :none`, `:builtin` = in-BEAM → no OS stats, no controls) with a terminal `exit_code`/`reason`; `ProcessesLive.Format` is the pure total display layer → `live/processes_live/CONTEXT.md`, `components/CONTEXT.md`.

### Task archive

An opt-in per-agent archive (one row per successfully completed agent), GATED on the task's `:archive` opt (`ArchiveHelpers.archive_opt?/1`); gotchas: `lib/evo_dash_web/CONTEXT.md` ("Known Issues — Task Archive Display").

- The archive NEVER rides a page load: pages read a lite task row and rosters/entries arrive via `NodeContext.list_task_archives/3` / `get_agent_archive/3`, cached per `{task_id, node}`; `ArchiveHelpers` windows accumulation to the newest 500 and takes the next offset from the cumulative RAW row count (never `length(archive_records)`), and a short page ENDS the archive.
- `TaskExportController` pages 200 rows WITH results until a known `total`, an empty page or a short page; `fetch_page/3` is the ONE call site passing `include_results: true` + `include_settings: true`. Contracts: `live/review_live/CONTEXT.md`, `live/tasks_live/CONTEXT.md`, `components/review_components/CONTEXT.md`, `components/task_card_components/CONTEXT.md`, `controllers/CONTEXT.md`.

### Self-Reflective Task Mode & Guide Overlay

- **`:reflect`** — repo-less conversational task type whose ONLY dashboard entry point is `HomeLive` at `GET /assistant`, as the FALLBACK driver; it carries NO `:path` (cards nil-path-safe) and its result is the agent's final text → `apps/evo_git/CONTEXT.md` + `live/home_live/CONTEXT.md`.
- **Guide overlay** — `"guides"` events consumed by `LiveHooks.Guide` (registered LAST): node-filter, `@guide` assign, per-tab `guide_client_id` persistence and a `"guide_highlight"` push; `Layouts.app` renders the panel → `live_hooks/CONTEXT.md` + `assets/CONTEXT.md`.

### Genesis Assistant Page (`HomeLive` at `GET /assistant`)

ChatGPT-style chat that IS the Genesis Assistant; full contract: `live/home_live/CONTEXT.md`; approvals also `assets/js/CONTEXT.md` + `assets/css/CONTEXT.md`.

- ONE conversation = ONE long-lived interactive session whose identity is `/assistant?session=<agent_id>` (`SessionActions.url/2`, the agent id doubling as the `ChatHistory` chat id) — one worktree, one context, one `prompt_cache_key`; re-navigating reattaches.
- Send: `NodeContext.start_session/2` with a repo-less `EvoGit.Agents.SelfReflective` spec, then `send_session_message/4` (`%{text:, attachments:}`, `:queue`); a node that cannot run a session (`:interactive_root_only`, `:invalid_session_opts`, `:llm_not_configured`, missing API) falls back to the one-shot `:reflect` path.
- Live text: `Watch.attach/1` (subscribes in the LiveView process + registers a supervised watcher) plus the pure `Delta.apply_batch/5`, where the once-per-attach snapshot is the ONLY resync and fallback refetches guard the `changed_fields` KEYWORD LIST behind monotonic seq assigns.
- Approvals: `ApprovalWorkflow` loads `EvoGit.CommandApproval.pending/0` off-process through the node-aware boundary, ONE fixed-height status bar plus a single `<dialog class="modal">` shows ONE request (Deny / Allow-once), the tiers follow the root three-tier contract, responses go through the `:approval_responder` seam, and a failure keeps the request with an inline retry → `live/home_live/CONTEXT.md` (§ Approvals).

### Task Cancellation Model

The core model (graceful `:cancelling` with a 3-turn grace and preserved result/archive vs force kill → `:failed` with a nil result) lives in the root `./CONTEXT.md`; here `NodeContext.cancel_task/2` and `force_kill_task/2` are plain `EvoGit.RemoteNode` delegations and `TaskCardComponents.show_review_button?/1` shows Review for every FINISHED task (`:completed`, `:cancelled`, `:failed`; repo-less `:reflect` excluded) and never for `:paused` — the ROUTE is wider than the "Needs review" triage bucket (`:completed` + nil `review_status`).
UI: card Cancel (`[:pending, :running, :awaiting_input]`) behind a confirmation modal, three-dot Force kill (`[:running, :awaiting_input, :cancelling, :pausing, :paused]`), Delete behind a "Danger zone" divider; `:cancelling` renders the AMBER busy family end-to-end and `:awaiting_input` the violet idle-session family with a reply box plus a confirm-gated Close session → `components/CONTEXT.md` (review matrix), `live/tasks_live/CONTEXT.md`.

### Task pause & resume (dashboard half)

A pause SNAPSHOTS the whole task tree and a resume THAWS it in place: the dashboard presents one task-level snapshot, never a per-agent drain.
`:pausing` is still WORKING (in-flight tool batches get a bounded quiesce budget) → amber busy family and it pulses; `:paused` is NON-terminal (no wrapper/lease, `finished_at` nil, survives `clear_finished_tasks`) in its OWN blue `info` family, never pulsing; `pause_kind` is `:clean | :dirty | nil`, the **18th** task-summary key.
Every pause/resume string states the snapshot/thaw contract, and every per-task action is gated by the page's ONE `action_busy` map (`%{task_id_string => :pause | :resume | :cancel | :force_kill | :close | :delete}`) with EVERY mutation running off-process through `EvoDash.SafeCall.start/3,4`.
No dashboard surface renders a paused run's agent tree or roster (`/agents` builds from LIVE agent summaries only; a paused card shows an `agent_count` NUMBER) and a workspace run's Pause is refused at both the modal-open and the confirm step → `live/tasks_live/CONTEXT.md` (§ Pause / resume), `components/task_card_components/CONTEXT.md`, root `./CONTEXT.md` + `docs/task-pause.md`.

### LiveView Pages (`./lib/evo_dash_web/live/`)

Handlers and purposes are in §Routes; per-page contracts live in each page's child CONTEXT.md.
All LiveViews register `LiveHooks.NodeAware` on_mount (via the `evo_dash_web.ex` macro), call `assign_node/2` in `handle_params/3` and pass node context to `Layouts.app`; `ProjectsLive` owns the palette/overview/task form (`TaskFormComponents.task_form/1`, `data-layout="compact"|"expanded"`, `AdaptiveInput` hook) → `live/projects_live/CONTEXT.md`, `TasksLive` loads summary rows once and filters status/`session_mode` SERVER-SIDE over rows AND total → `live/tasks_live/CONTEXT.md`, `AgentsLive` is the dual-view inspector fetching TASK-SCOPED → `live/agents_live/CONTEXT.md`, `SystemLive` orders Software Update → Self-Check → charts → System Controls → `live/system_live/CONTEXT.md`, `SettingsLive` performs NO cross-node RPC in `mount/3` and seeds every loading flag → `live/settings_live/CONTEXT.md`.

### GitHub Issue Integration

`EvoDashWeb.WorkbenchGitHubOwner` is the routed owner for the local Source Control pane and its GitHub Issues flow; the workspace's PRIMARY member checkout is used for upstream detection, never the `vct:` point.
The Git pane's Issues footer dispatches through `phx-hook="WorkbenchGitHub"` + `data-github-push-target="#workbench-github-owner"`; there is no separate GitHub or Recent-workspaces tool in the header.
`EvoDashWeb.ProjectsLive.FixIssue.start/3` remains the ONE `:evolve` start path (destination `/projects?project=<selection>&wb_task=1`, refusals surfaced verbatim); env seams resolve at spawn time and evo_dash never calls gh/git directly → `lib/evo_dash_web/live/projects_live/CONTEXT.md` and `lib/evo_dash_web/components/CONTEXT.md`.

### UI Components (`./lib/evo_dash_web/components/`)

`CoreComponents` (base + flash kinds + `icon/1`), `ProjectComponents`, `TaskFormComponents`, `LLMSelectionComponents`, `TaskCardComponents` (summary-map-safe), `ArchiveComponents` (+ `ArchiveHelpers`), `ReviewComponents`, `AgentsComponents`, `SettingsComponents`, `RemoteGateComponents` (`gate_active?/1`), `Layouts` (sidebar shell, theme/language/node selectors) — field-usage audit + known issues: `components/CONTEXT.md`.

### Auto-Update (Tauri Updater)

Dashboard-side Tauri-updater integration: the hub `EvoDash.UpdateStatus` (phases `:idle|:checking|:up_to_date|:available|:ready|:error|:applying`, once-per-version auto-download guard, `desktop?/0`/`visible?/1`/`notify_only?/0`), the global on-mount hook `LiveHooks.UpdateStatus` and the `UpdateStatus` JS hook (30 s-delayed startup check + 6 h periodic); the Rust commands are a separate workstream, so the JS invokes them defensively.
The SystemLive Software Update card is gated on `UpdateStatus.visible?(@current_node)`, apply is idle-gated, and a busy system opens a wind-down modal that graceful-cancels ALL active tasks before a warned force-kill fallback; the local-only Genesis Source card is `Code.ensure_loaded?`-guarded behind runners → `live/system_live/CONTEXT.md`, `lib/evo_dash/CONTEXT.md`.

### Code Review Page — Node-Aware (SSH Remote Support)

Remote-node tasks are reviewable end-to-end; ALL review operations run in supervised tasks (`ReviewLive.Actions` + `LoadData`) and the LiveView only applies `{:review_data_loaded, ...}` / `{:review_action_result, ...}` behind task/node/seq stale guards.
`LoadData.load/3` fetches a LITE task via `NodeContext.get_task_lite/2` (NO archive; nil on RPC failure → error state), the Archive tab pages on demand, diffs are LAZY, every op goes through `NodeContext` with `RemoteNode` returning values VERBATIM, and Resume navigates to `/projects?resume_from=<id>&starting_commit=<sha>&project=<path>[&node=]`.
Merge + conflict is PER-REPO: one card per repo with its own `merge` form, Reject and `MergeCheck` dry-run, a `phx-confirm`-gated "Merge all repositories" folding every unresolved change-bearing repo, and `auto_resolve` stays PRIMARY-scoped → `live/review_live/CONTEXT.md`, `components/review_components/CONTEXT.md`.

### Workspace runs — one result entry per member

A task or interactive session admitted on a workspace point (`vct:///workspaces/<slug>`) is a WORKSPACE RUN (`docs/workspace-model.md` §3): its opts carry `:workspace` (a `%EvoGit.Core.Workspace{}` or the STRING-keyed `Workspace.to_map/1` value) plus `:workspace_point`/`:vct_point`, every member is WRITABLE through its own worktree, NO `foreign_repos` opt exists, and its result carries `repos: %{member_id => %{"commit_sha" => sha, "branch_name" => branch | nil, "base_sha" => sha}}` — one entry per roster member (a member without changes keeps its entry with a nil branch) — with the PRIMARY member mirrored into the top-level `commit_sha`/`branch_name`, plus `vct: %{"point" => point, "commit_sha" => sha}` for the workspace-context commit in the VCT root repository.
No dashboard surface resolves a task back to its workspace: a task's project identity comes from its own opts (`WorkspaceFacts`) and every list/filter keys on the stored `project_path`, which for a workspace run is the workspace PHYSICAL directory `<vct_dir>/workspaces/<slug>` (the point lives in `opts[:vct_point]`/`opts[:workspace_point]`), so a legacy row carrying only an OS-path `project_path` is never grouped under a workspace and the Tasks project filter plus the sidebar Active Tasks grouping label such a run by `Path.basename(project_path)` — the slug — never by the workspace display name.
`workspace_for_path/2` is an OPEN/settings resolver only (Projects opening a path, the settings loader), never a per-task lookup; the overview's recent-task read filters a workspace by its POINT because the store's `vct:` project-path filter also matches `opts."vct_point"` (the `overview.ex` comment saying a workspace task's `project_path` "IS the point" is inaccurate about the stored value, though the filter still works).
`EvoDashWeb.WorkspaceFacts` (`components/workspace_facts.ex`) is the ONE reader (`workspace/1`, `workspace?/1`, `point/1`, `name/1`, `legacy_virtual_node?/1`, `pausable?/1`, `members/1`, `member_ids/1`, `primary_id/1`, `member_count/1`, `multi_repo?/1`, `result_repos/1`, `repo_entries/1,2`, `any_changes?/1`, `vct_root_commit/1`, `vct_root_point/1`), TOTAL over a summary map, a `%EvoGit.TaskInfo{}`, a decoded opts keyword list, a result envelope or nil.
Task card, Tasks, Review and Export all read those facts: the collapsed card adds the display name + member-count badge and one `gettext("VCT point")` line, the expanded card the ORDERED roster and the labelled `Workspace context commit`; Review renders ONE card per member (merge/reject/check per member, `create_pr`/`extract_skills`/review status/`:commit` PRIMARY-scoped) and a workspace run is never resumable; Export adds ONE `workspace` head block → `components/task_card_components/CONTEXT.md`, `live/review_live/CONTEXT.md`, `live/tasks_live/CONTEXT.md`, `controllers/CONTEXT.md`.

### Workspace — palette, activation, member editor

The dashboard's project surface (the Projects page) lists WORKSPACES ONLY (`EvoGit.VCT.workspace_entries/1,2` flat entry maps, ONE row per workspace by display `name`): there is no separate repository-link list, no separate "Workspaces" section and no member picker.

- **Open** — `ProjectFlow.request_open/3` runs `WorkspaceEdit.resolve_open/2` OFF-process: a workspace point resolves the loaded entry, while a repository point or an absolute OS path resolves the workspace that owns it, linking the repository and creating (or finding) its workspace with that repository as the primary member; the answer lands behind node/seq stale guards and `ProjectFlow.activate/2` performs the synchronous half from the ALREADY-LOADED roster.
- **Palette** — `ProjectComponents.filter_projects/2` searches display name, slug, point, description and every member's name/path; item order is the filtered rows, then Open by Path, then Create New Project (local only).
- **Member editor** (`#project-workspace-details`, `#project-workspace-members`) — editable display name, slug and description beside the read-only point, and the ORDERED member list with add/remove/move over `WorkspaceEdit.add_member/3`, `remove_member/3`, `move_member/5`; the `genesis.toml`/dev-command sections stay scoped to the PRIMARY member's repository.
- **Slug editor (the ONE way a point moves)** — `#workspace-slug-input` sits above the read-only `vct:///workspaces/<slug>` row; `save_workspace_details` → `WorkspaceEdit.save_details_with_slug/6` validates a CHANGED slug (`Workspace.valid_slug?/1`: one segment, no `/`/`\`, no whitespace, not `.`/`..`, no control chars) BEFORE any write, saves name/description against the current point, then calls `NodeContext.change_workspace_slug/3`; an unchanged slug is NEVER validated, so a legacy spaced slug stays editable and `:invalid_slug` can never block a name-only save.
  Success flashes `gettext("Workspace slug changed.")` and announces `{{:workspace_settings_saved, :slug_changed}, node, new_point}` to the hosting page, which live-navigates to the NEW point (`/projects/settings?project=vct:///workspaces/<new>`) — the old point never stays in the URL.
  Error vocabulary passes through verbatim: `:not_found | :not_a_workspace | :reserved_point | :invalid_slug | :slug_taken (gettext("That slug is already in use.")) | :store_unavailable | :vct_unavailable`, mapped by `ProjectsLive.Workspace.error_message/1`.
- **Task start** — `TaskSubmit.build_opts/6` sends the workspace POINT as the admission `path` with no foreign opts, settles any genesis request to evolve (a workspace can never scaffold a repository) and refuses a workspace with ZERO resolved members.
- **Overview / Assistant** — roster, point and physical path are read-only facts and both overview actions target the point's own exec path; a workspace-scoped conversation is workspace-scoped read-only (`live/home_live/workspace.ex`) while the general `/assistant` session stays repo-less.

### Config Status & Reload Semantics

`config_status` drives the global layout warning and the Settings "Missing Configuration" banner (a core health verdict, NOT a substitute for canonical selection validation); Settings' "No LLM Model Configured" banner checks `ConfigIO.model_selections(@file_config)`; Projects' first-run gate is `EvoGit.Config.VersionState.onboarding_needed?()` → `/welcome`.
Config I/O: the dashboard touches `config.toml`/`credentials.toml` with `File` APIs in exactly TWO places (`welcome_live/setup.ex`'s raw-TOML read-modify-write base and `settings_live.ex`'s mount-only `File.exists?` hint); every other read goes through `EvoGit.Config.resolve/0,1`, `credentials/0`, `config_status/0`, `VersionState` or pure `Schema.*` projections, and no write exists outside the core save APIs (`ConfigSave.start/4` → `NodeContext.save_user_config/2`, `save_credentials/2` + remote `reload_remote_config/1`, the `agents.toml`/`remote_connections.toml`/`version_state.toml` APIs).
Post-save freshness is never polled: the workbench settings window is an `<iframe>` whose only parent signal is the client-side `genesis:close-settings-window` postMessage (which on Projects pushes `retry_model_selection`), and `{:config_reloaded, node, dir, generation}` is consumed by ProjectsLive ONLY — every other page surfaces an outside edit on its next remount → `live/CONTEXT.md`, `live/settings_live/CONTEXT.md` (§ Config Read/Write Freshness), `live/projects_live/CONTEXT.md`.

## Constraints

- Depends on `:evo_git` at compile and runtime (persistence/registry code lives there; evo_dash owns none); port 4100 in development on Bandit; Tailwind CSS 4 + DaisyUI (no Node.js toolchain), JS bundled by esbuild; task state in the core's SQLite (xqlite Rust NIFs, no external DB server).
- The registry IS the core's VCT (`EvoGit.VCT` owns `vct_links`): the dashboard's project page lists the WORKSPACE roster (`NodeContext.workspace_entries/1,2`, ordered by display name), while `vct:///projects/<basename>[-N]` links remain the canonical registration of an individual repository and are what a workspace member points at; the `max_projects/0` cap (100 default, oldest evicted) applies to repository links and workspaces are uncapped, and reserved links (`vct:///genesis-source`) are absent from `projects/1`/`search/2`.
- Every VCT read/write goes through `NodeContext` (`workspace_entries/1,2`, `create_workspace/4,5`, `workspace_for_path/2`, `rename_workspace/3`, `set_workspace_description/3`, `change_workspace_slug/2,3`, `add_workspace_member/4`, `remove_workspace_member/3`, `reorder_workspace_members/3`, `delete_workspace/2`, `workspace_members/2`, `workspaces_for/2`, `projects/1`, `link_project/3`, `forget_project/2`); roster reads degrade to `[]`, mutations return `{:error, reason}`, `create_workspace/4,5` is an idempotent slug-keyed UPSERT, every successful mutation broadcasts `{:vct_updated, node}`, and the Forget action (`gettext("Forget workspace")`) removes the WORKSPACE row through `delete_workspace/2` (member repositories and their links stay) → `lib/evo_dash/CONTEXT.md`.
- `NodeContext.change_workspace_slug/2` (local node) and `/3` (node-first) are the ONLY slug boundary: they resolve a call-time `Application.get_env(:evo_dash, :workspace_slug_runner)` seam (a 3-arity fun `(node, key, new_slug)`, default the core `EvoGit.RemoteNode.change_workspace_slug/3`) inside `EvoDash.VCTScope.scoped/1` and pass every reason through verbatim; app-env tests stub that seam instead of the core.
- **A workspace groups one or more projects** (`docs/workspace-model.md`): a `kind: "workspace"` link (`vct:///workspaces/<slug>`, `path: nil`, editable `name`/`description`, ordered `members`) runs ONE agent scope over its member repositories; the slug is IMMUTABLE, members are WRITABLE, and the workspace node directory itself is writable only through the context tools (`write_context`/`edit_context`, committed to the VCT root). Workspace runs are not pausable in this version (`{:error, :not_pausable}`) → `apps/evo_git/CONTEXT.md` + `docs/workspace-model.md`.
- **No product copy says "mount"**: the visible VCT identity is the `gettext("VCT point")` row in the workspace overview (plus the reserved `vct:///genesis-source` point on the Genesis Source card) and workspace removal is labelled `gettext("Forget workspace")`; the word only remains in the older-remote-node compatibility atom `:mount_project/2` and in Phoenix LiveView's own `mount/3`.
  `EvoDash.NodeContext` is the ONLY `EvoDash`-side caller of the core VCT API; `LiveHooks.WorkbenchPage` forwards VCT notifications from the routed view to the bound shell, which refreshes Recent workspaces for a visible host, while ProjectsLive refreshes its own workspace data.
- LiveView data-load & exit-safety: no blocking task-store/registry/cross-node RPC call in the LiveView process, no wedging loading flag (`:exit`/timeout → retry-able error), no unbounded blob render; everything runs through `EvoDash.SafeCall` (`run/1,2`, `start/3,4`) with `TaskSupervisor` + a self-message carrying a monotonic seq and a node stale-guard, and blobs/collections pass `Helpers.blob_preview/2`/`list_preview/2` or `ArchiveHelpers.build_tree_capped/2` → `live/CONTEXT.md` (§ async data-load & exit-safety contract, § Test seams), `components/CONTEXT.md`, `lib/evo_dash/CONTEXT.md`.
- **Data safety**: `handle_*` callbacks have NO try/rescue (a Store failure crashes the GenServer and the supervisor restarts it; WAL keeps data safe), `EvoGit.Store.Codec` is total encode / raise-on-bad-decode, `safe_select_all_tasks/projects` SKIP corrupt rows with a `Logger.warning`, and lease checking is two-check one-shot (startup reconcile + one `:lease_sweep`, `lease_expires_at` renewed every 60 s) → `apps/evo_git/CONTEXT.md`.
- **`try/rescue` policy**: never wrap LiveView config/core-value loading (`EvoGit.Config.*`, `EvoGit.AgentScheduler.*`) — let it crash truthfully; JSON via non-crashing `Jason.encode/1` + `case`; atoms from untrusted input via a whitelist `Map.get/3` (never `String.to_existing_atom/1` + rescue, never bare `String.to_atom/1`); ETS via `:ets.info/1`. Acceptable only with a "expected error?" + "cleanest approach?" comment: `terminate/2`, deliberate data-recovery boundaries, untrusted persisted data with no non-crashing variant, test teardown rescues.
- Naming: domain modules in `./lib/evo_dash/`, web modules in `./lib/evo_dash_web/`; build via `mix assets.build` (esbuild + tailwind) and `mix assets.deploy` (minified + digested); supervision `:one_for_one`, `max_restarts: 10`, `max_seconds: 60`, so the Endpoint survives a transient TaskRegistry restart.
- **No context-tree UI**: no repo directory/node hierarchy, node browser or CONTEXT.md viewer; context addressing exists only as the evolve-only "Starting Node" (`:node_path`) field (`task_form_components.ex`) and AgentsLive's per-turn `CONTEXT_TREE` dump, the nearest hierarchies being the agent tree, the review file/diff tree and archive trees.
- Desktop gating: desktop-only code (`DesktopLifetime`, update integration) stays inert outside the Tauri shell, so `genesis_server` never activates it; env `EVOGIT_DESKTOP` / `EVOGIT_LIFETIME_PORT`.

## Desktop Mode (Tauri Shell)

The backend is a **standalone web server** with no desktop-shell dependency (no `:desktop`); desktop mode is provided externally by a Tauri shell (repo root `./desktop/`) launching the backend as a sidecar.

- **Directory picking is server-side** via `EvoDash.DirectoryPicker` (native tools, `:wx` fallback) — NOT Tauri, NOT the browser File System Access API: the `DirectoryPicker` hook pushes `directory_pick` → `ProjectsLive` (local node only; remote/headless → `unavailable`) → picker GenServer → `picker_result:<picker_id>`; disable via `config :evo_dash, :directory_picker, enabled: false`. `EVOGIT_DESKTOP` is referenced by `UpdateStatus.desktop?/0` and `DesktopLifetime`'s gating, and `:wx` ONLY by `DirectoryPicker` + its `Wx` seam (`genesis_server` stays wx-free).
- **Tray quit confirm**: tray "Quit Genesis" → Rust emits `quit-requested` → the `DesktopQuit` hook pushes `desktop_quit_requested` → `LiveHooks.DesktopQuit` shows a confirm dialog on ANY page → confirm runs graceful `System.stop(0)` through the `:desktop_quit_stop_fun` seam (150 ms-delayed, NO force quit, no timeout) → `live_hooks/CONTEXT.md` + `desktop/CONTEXT.md`.

## Internationalization (i18n)

EvoDash uses **Gettext** (`EvoDashWeb.Gettext`, `use Gettext, otp_app: :evo_dash`, imported via `html_helpers/0`); all user-facing strings are `gettext`-wrapped while the `:evo_git` core stays English-only, the backend declares `split_module_by: [:locale, :domain]` (keep it), and dynamic locale comes from `root.html.heex`'s `Gettext.get_locale(EvoDashWeb.Gettext)`; detail: `lib/evo_dash_web/CONTEXT.md` → "i18n / Gettext Backend".

**Development policy** — root `./CONTEXT.md` → "Internationalization (i18n) Development Policy": never run `mix gettext.extract`/`merge`/`translate` during feature work, just write `gettext`-wrapped strings, and add a **Chinese comment** beside a `gettext` call when a meaning needs anchoring for the release-time AI translator — the ONLY i18n work expected during development.

<!-- genesis:local -->

## Local: release-time, packaging & research detail

### Project identity & naming (current state)

- A workspace's display name is its stored `name` (`Workspace.display_name/2` falls back to the slug then the point) and is EDITABLE through the Workspace Settings details form (`save_workspace_details` → `WorkspaceEdit.save_details/5` → `rename_workspace/3` / `set_workspace_description/3`); creating a workspace defaults the name to its PRIMARY member's repository directory basename (the derived slug reuses that name, so a spaced basename yields a spaced slug that the slug rule refuses to newly create yet never blocks editing).
- The workspace SLUG is the point's last segment and the registry row's primary key, editable only through `WorkspaceEdit.save_details_with_slug/6` → `NodeContext.change_workspace_slug/2,3`, which preserves name/description/member order and repoints persisted task references; display name and slug are independent values.
- The workspace MEMBER LIST is the only declared-member source on the card, Tasks and review sides (`EvoDashWeb.WorkspaceFacts.repo_entries/1,2`), so a member without commits stays visible with a nil branch ("no changes").
- No production code reads a stored legacy `opts[:foreign_repos]`, and no repository-writability flag exists: every workspace member is writable.

### Mix Tasks

- `mix translate` — (release-time only) AI POT translation via `deepseek-v4-flash`; `mix translate <pot_file> <lang1|all> [lang2] ... [--force] [--prefix <prefix>]`.

### Static assets & release configuration

- **Static assets** (`priv/static/`): `favicon.ico` + `images/favicon.svg` are DERIVED from `images/logo.svg` (source of truth; dark gray `#373435` + red `#C8383C`, aspect ≈ 1.2334); `images/logo-alt.svg` is the dark-theme variant; regeneration recipe: `assets/CONTEXT.md` → "Static assets" (that file's Local section).
- **Release configuration** (owned by the ROOT `mix.exs` — this app has no `rel/`): releases `genesis` (both apps, dev), `genesis_desktop` (bakes `evo_dash: [desktop_release: true]`, bundled as a Tauri resource) and `genesis_server` (the only headless distribution: dashboard server AND SSH remote daemon, wx-free, `include_erts`); `config/runtime.exs` handles `PHX_SERVER=true` and server mode; production needs `SECRET_KEY_BASE` + `PHX_HOST`.

### Backend Boot Order (HTTP listener is bound LAST)

The Tauri readiness probe measures the ENTIRE umbrella boot — the port accepts connections only after `:evo_git` has fully started.

- `evo_dash.app` lists `:evo_git`, so `EvoGit.Application.start/2` completes first (incl. `Store.init/1` → synchronous `Store.Boot.start_dynamic/2` migrations and `TaskRegistry.init/1`'s lease read); the endpoint is the LAST child of `EvoDash.Application` and Bandit/ThousandIsland binds synchronously in its Listener `init/1` before `start/2` returns (`server: true` from `config/runtime.exs`), so a slow `:evo_git` boot presents as "backend unavailable" with no listener.
- **Boot observability is thin**: neither app logs a boot line, and `backend.log` exists only via the root `config/runtime.exs` (`type: :file`, APPENDED, 10 MB × 5 files); the markers are Ecto's `Migrations already up` and `Running EvoDashWeb.Endpoint with Bandit <vsn> at <address>:<port> (http)` per successful bind at `:info`, plus `… failed, port <port> already in use`. `PORT`/`PHX_IP` are read ONCE per BEAM; a BOOT bind failure aborts `start/2` while a RUNTIME restart retries to the endpoint supervisor's intensity (3/5 s) then `EvoDash.Supervisor`'s (10/60 s).
- `DesktopLifetime` is the ONLY self-exit (5 connect attempts × 200 ms, 1 s timeout, then a warning + `System.stop(0)`; exit 0 is INTENTIONAL to the Tauri watchdog → silent quit, not the error page — `lib/evo_dash/CONTEXT.md`), and the shell error page is NOT the first-run `push_navigate(to: "/welcome")`: that 302 on `GET /` is real, but the load latch matches host+port only and post-upgrade launches never take it, because `VersionState.onboarding_needed?/0` keys on the version-state FILE existing.

### Internationalization — release-time detail

**Product-name convention**: "EvoX Genesis" renders localized in CJK locales — zh_CN 天演 · 启元 / zh_HK 天演 · 啟元 / ja 啓元 (EvoX stays Latin in ja); the ja rendering lives in the `mix translate` ja glossary (`lib/mix/tasks/translate.ex`, `"Genesis" => "啓元"` / `"EvoX Genesis" => "EvoX 啓元"`) and in `priv/gettext/ja/LC_MESSAGES/default.po` msgstrs (the `Co-authored-by: Genesis <noreply@evogit.ai>` trailer literal inside one config-description msgstr stays ASCII and must NOT be renamed).

## Research Notes — ReqLLM-Native Multimodal (Image/Audio) Attachments

Refines the root `./CONTEXT.md` note ("Research Notes: PDF/DOCX → Plain Text Extraction"): the plain-text pipeline (`EvoDash.AttachedFile.read/1` + `ex_pdf`) is unchanged, and image/audio attachments are ADDITIONALLY staged as raw-binary content parts (`AttachedFile.read_kind/2` — image/audio kinds, extension allowlist, 15 MiB cap) into the Projects page's `:staged_attachments` and submitted as the `:attachments` task opt (base64 `"data"`, string-keyed maps) → `lib/evo_dash/CONTEXT.md` + `live/projects_live/CONTEXT.md`.

- Part types are `:text | :image_url | :video_url | :image | :file | :thinking | :provider_block` (no `input_image`/`input_audio`), and encoding is per-provider at encode time — the OpenAI-compatible flock turns ANY `:file` bytes into an `image_url` data-URI (silently mis-encoding non-images) — so check BOTH codec path and modality: capability truth is `:llm_db`'s `%LLMDB.Model{modalities: %{input: [...]}}` (`LLMDB.model/2`), with no "accepts image?" helper. Under `EvoGit.Config.LLMCatalog` the reachable set is anthropic (image), openai (image + pdf), google (image + audio + video + pdf), deepseek-v4-flash-vision-exp (image), openrouter (image + pdf + mp3/wav audio).
