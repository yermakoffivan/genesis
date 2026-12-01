# ProjectsLive — Support Modules & Page Notes

## Intent

Support modules for `EvoDashWeb.ProjectsLive` (`GET /` and `GET /projects`) plus the durable design notes for the Projects surface: the workspace palette, opening and editing a workspace, the project overview, task launch, and node handling.
A WORKSPACE is the project unit: one workspace = one selection, one task scope, one draft scope, one overview.
The governing rule of this node is that no `ProjectsLive` process ever blocks on a task-store or RPC call — §The Rule below is the full contract.
Cross-suite test mechanics: `test/evo_dash_web/live/CONTEXT.md`; widget detail: `../../components/CONTEXT.md`; draft identity: `../draft_scope.ex` + `../CONTEXT.md` §Draft scope; model: `docs/workspace-model.md`.

## Routing Table

| Module (file) | Key functions | Responsibility |
|---------------|---------------|----------------|
| `Workspace` (`workspace.ex`) | `entry/2`, `selected/1`, `primary_member/1`, `primary_path/1`, `resolved_members/1`, `missing_refs/1`, `member_names/1`, `secondary_line/1`, `display_name/2`, `slug/1`, `ordered_member_ids/1`, `move/3`, `member_ref/2`, `ref_text/1`, `error_message/1`, `launch_error_message/1`, `member_path/1`, `member_role/1`, `member_label/1` | PURE, total workspace-entry helpers: normalization to the page's entry shape, primary member/path, member ordering and the user-facing refusal copy |
| `WorkspaceEdit` (`workspace_edit.ex`) | `resolve_open/2`, `save_details/5`, `add_member/3`, `remove_member/3`, `move_member/5` | the off-process workspace WRITE/OPEN bodies (resolve-and-register, rename/describe, member add/remove/reorder) — every call runs inside a supervised task and answers `{:ok, value} \| {:error, reason}` |
| `ProjectFlow` (`project_flow.ex`) | `normalize_project_path/1`, `normalize_remote_project_path/2`, `absolute_path_for_node?/2`, `link_point_for/2`, `create_project/2`, `create_local_directory/1`, `open_workspace/2`, `request_open/3`, `open_project/2`, `select_project/2`, `activate/2`, `overview_url/2` | activation flows: pure path normalization + point lookup, the palette's workspace navigation, the async open request, the pure socket activation and the overview URL builder |
| `Palette` (`palette.ex`) | `mode_atom/1`, `item_count/3`, `next_index/2`, `prev_index/1`, `handle_key/3` | pure palette index arithmetic and socket-in/socket-out key handling (`Escape`/`ArrowUp`/`ArrowDown`/`Enter`); Enter delegates to `ProjectFlow.open_workspace/2` |
| `AsyncLoad` (`async_load.ex`) | `maybe_spawn/2`, `handle_result/5` → `{socket, applied?}`, `default_batch/6`, `load_custom_agents/1`, `load_projects/3` | the connected-mount / selection-change BATCH loader — the ONE place node-scoped page data is fetched off-process (custom agents, canonical picker bundle, workspace roster, terminal ids, local-only auto-activate flag) behind generation/target/node/path guards |
| `Overview` (`overview.ex`) | `visible?/1`, `compose_task?/1`, `workspace_token/1`, `token/1`, `scope/1`, `workspace_slug/1`, `member_options/1`, `missing_refs/1`, `assistant_path/1`, `default_draft_path/1`, `draft_id/0`, `load/2`, `maybe_spawn/1`, `overview/1` (HEEx) | the project-overview landing surface: pure scope/member/identity/path helpers, the `overview/1` component, and the off-process loader (git snapshot + five recent task summary rows) |
| `TaskSubmit` (`task_submit.ex`) | `mode/1`, `settle/2`, `settle_ui_mode/2`, `build_opts/6` | the PURE launch payload (mode mapping, workspace settling, opt assembly) ending in `LaunchOptions.apply/2`; no I/O, no socket |
| `LaunchOptions` (`launch_options.ex`) | `apply/2` | pure launch policy (scope/readiness/restore gate, model-spec lock, custom agent, quality, explicit `:persistent_state`), shared by normal submissions and GitHub fixes |
| `ModelSelectionScope` (`model_selection_scope.ex`) | `current/1`, `pending_remote?/1`, `bundle/1`, `bundle?/1`, `settle_dropped/2`, `invalidate/2` | server-only picker-bundle ownership `{target_id, beam_node}`, readiness/error validation, choice-preserving invalidation |
| `Project` (`project.ex`) | `load_model_selection/0,1,2` + `…_from_config/2`, legacy `load_model_profiles/0,1`, `detect_mode/1,2`, `new_codebase?/1,2`, `path_suggestions/2,3`, `project_config_mtime/1`, `refresh_config/2`, `load_project_config/1,2,3`, `validate_project_name/1`, `task_notification_content/1` | pure project/path helpers plus the local config, mode-detection and filesystem reads callers run off-process |
| `StatePersistence` (`state_persistence.ex`) | `draft_scope/1`, `maybe_persist_state/1`, `maybe_persist_model_selection/1`, `model_selection_state/1`, `maybe_restore_model_selection/2`, `maybe_clear_state_on_node_switch/3`, `maybe_restore_assign/3`, `maybe_restore_task_mode/2`, `maybe_restore_quality_level/2`, `maybe_restore_show_project_settings/2`, `maybe_restore_task_archive/2`, `maybe_restore_persist_agent_state/2`, `maybe_restore_show_advanced/2`, `clear_node_state/1` | per-`{node, token}` form-state persistence, canonical model-spec restoration and migration — assigns + `push_event` only |
| `AttachFile` (`attach_file.ex`) | `attach_picker_id/0`, `start_text_read/3`, `start_binary_read/4`, `handle_loaded/6`, `count_cap_reached?/1`, `push_count_cap_error/2` | attach-file READ pipeline (local reads OFF-PROCESS); text → prompt Markdown block, image/audio → staged attachment, failure → flash + `%{error: true}` |
| `Attachments` (`attachments.ex`) | `manual/2`, `start_pick/3`, `loaded/5` | page-side attachment DISPATCH only; `:attach_pending` (`%{picker_id => base_prompt}`) is its only guard |
| `Commands` (`commands.ex`) | `lookup(commands, name)`, `run(cmd, project_root)`, `truncate_output/1` | the project-command registry and the ONE `System.cmd` execution (30 s timeout, justified `try/rescue`), always inside a supervised child so the command runs OFF-PROCESS |
| `Notifications` (`notifications.ex`) | `load_terminal_ids/0`, `spawn_scan/4` | terminal-id projection + one lite task read per NEWLY terminal id, LOCAL context only |
| `GitHub` (`github.ex`) | `idle_issues/0`, `maybe_check/1`, `maybe_reset/2`, `handle_status_result/4`, `open_modal/1`, `close_modal/1`, `filter_state/2`, `fix_issue/2`, `handle_issues_result/5`, `handle_fix_result/5` | upstream/issues/fix-issue async flows over `NodeContext` + the `:github_*_runner` seams, scoped to the primary member repository |
| `PhysicalPath` (`physical_path.ex`) | `active_point/1`, `maybe_spawn/1`, `handle_result/5` | one off-process `NodeContext.physical_path/2` per `{node, point}`, seq + node + point guarded, no polling |
| `RemoteView` (`remote_view.ex`) | `task_configuration/1`, `connecting_state/1`, `error_state/1` | the shared local/remote composer body (Task Options + the Project Settings disclosure) and the remote connection states |
| `Assigns` (`assigns.ex`) | `assign_form_defaults/1` | PURE; no store calls, no RPC |
| `../../components/project_components.ex` | `project_omnibox/1` + `defdelegate` to `Palette`, `ProjectSettings` | the palette shell (`#project-omnibox`, `#project-palette`) and the Project Settings entry points |
| `../../components/project_components/palette.ex` | `filter_projects/2`, `menu/1`, `open_path/1`, `new_project/1` | the workspace rows plus the Open by Path and Create New Project actions |
| `../../components/project_components/project_settings.ex` | `panel/1`, `tab/1`, `body/1`, `link_identity/1` | the inline Project Settings editor (workspace details + ordered member editor) and the shared in-place window body |
| `../../components/project_components/workspace.ex` | `point/1`, `slug/1`, `name/1`, `description/1`, `members/1`, `missing/1`, `nested/1`, `secondary/1`, `member_id/1`, `member_role/1`, `member_label/1`, `member_path/1`, `primary_path/1`, `ref_string/1` | PURE, total readers over a workspace entry/link for the components |
| `../../components/task_form_components.ex` | `task_form/1`, `task_options_tab/1`, `persist_agent_state_toggle/1` | the shared composer surface (`#task-form`, `#task-launch-button`, the fused mode+speed and model capsules) |
| `Info` (`info.ex`) | `handle/2` | the whole `handle_info/2` cluster moved verbatim out of the page module — PubSub broadcasts plus every async result continuation, same clause heads, same assigns, same `{:noreply, socket}` returns |
| `Events` (`events.ex`) | `handle/3` | the event-name router behind the page's ONE delegating `handle_event/3` clause — one clause per event name the page used to define, dispatching to `Events.Project.handle/3` or `Events.Task.handle/3` and defining NO catch-all (an unknown event falls out exactly as before) |
| `Events.Project` (`events/project.ex`) | `handle/3` | project/palette, workspace-editor, remote-node, project-settings and path/directory-picker events, plus `copied`/`tauri_detected`/`platform_info`, `restore_state` and `run_command` — moved verbatim out of the page module |
| `Events.Task` (`events/task.ex`) | `handle/3` | task form (mode/quality/agent/model selection), the task launch (`task_submit`), task management (`cancel_task`, `clear_task_history`, `delete_task`), the GitHub issue flows and `compose_task` — moved verbatim out of the page module |

`projects_live.ex` keeps only the `mount`/`handle_params`/`handle_event` surface, ONE `handle_info/2` catch-all delegating to `Info.handle/2`, and the `build_system_select/1` component — the page template is `projects_live.html.heex` and every cohesive helper lives in a module above or in `info.ex`.
Workbench chrome and the project window are NOT here: `../../components/` (`workbench_component.ex`, `workbench_active_tasks.ex`) and `../draft_scope.ex` own them.

## API Surface

### Workspace model

A workspace entry — what `Workspace.entry/2` normalizes and every page/component helper consumes — is `%{slug, name, description, point, path, members: [%{id, role, name, path, point}], missing, nested}`.
Members are in STORED order and the first one carries `role: "primary"`; `primary_path/1` is that member's resolved OS path (nil when it has none), and `missing`/`nested` hold the stored refs that did not resolve (a ref is a member's non-nil point, else its path).
The point is `vct:///workspaces/<slug>` and it is the ONE task/session admission value (`DraftScope.exec_path/1`), the page's `active_project_path` and the draft scope token — never a member path and never a `vct:` string handed to File, git or project-config reads.
The `slug` is IMMUTABLE (it IS the point); `name` and `description` are editable, and `Workspace.display_name/2` falls back from name to slug to the raw point for display.
Reads and writes go through `EvoDash.NodeContext`: `workspace_entries/1,2` (the BATCHED roster read), `workspace_for_path/2` (OS path → workspace), `create_workspace/4,5` (idempotent slug-keyed upsert), `rename_workspace/3`, `set_workspace_description/3`, `add_workspace_member/4`, `remove_workspace_member/3`, `reorder_workspace_members/3`, `delete_workspace/2` (the "Forget project" write).
A workspace runs ONE agent scope over its member repositories (each member writable, writes landing in per-agent member worktrees), the result carries a `repos` map entry per member, and workspace runs are not pausable in this version.
There is NO foreign-repo plumbing on this surface: a workspace's members ARE its extra roots, and a task never carries `:foreign_repos`.

### Palette

The palette is ONE list: one row per workspace, labelled by its editable name, with the secondary line being the description else the joined member names (`Workspace.secondary_line/1`) — never a repo-path row.
`Palette.mode_atom/1` maps the `palette_mode` param to `:menu`, `:open_path` or `:new_project`; `item_count/3` is the filtered rows plus the two actions (Open by Path, Create New Project, the latter hidden on a remote node) and drives `next_index/2`/`prev_index/1`.
`Palette.handle_key/3` owns the keyboard path: Escape closes, the arrows move the selection and Enter on `:menu` delegates to `ProjectFlow.open_workspace/2`, exactly like a pointer click.
Rows are `phx-click="open_workspace"` with `phx-value-point` and carry `data-workbench-project-point`; the per-row "Forget project" action is `phx-click="forget_project"` with the same `phx-value-point`.
`Palette.filter_projects/2` matches case-insensitively across name, slug, point, description, member name and member path, and the actions live in `../../components/project_components/palette.ex` (`menu/1`, `open_path/1`, `new_project/1`) behind the `#project-omnibox` / `#project-palette` shell.
`palette_keydown` is the page event for the key path and the palette assigns (`palette_open`, `palette_search`, `palette_mode`, `palette_selected_index`) reset whenever a selection is activated.

### Opening a repository → its workspace

`ProjectFlow.open_workspace/2` is the palette path: it takes a point, WHITELISTS it against the loaded roster, closes and resets the palette and `push_patch`es to the workspace point via `WorkbenchComponent.navigation_path/3` (a remote context keeps `&node=`).
`ProjectFlow.open_project/2` and `select_project/2` dispatch on the value — a `vct:///workspaces/…` point goes straight to `open_workspace/2`, anything else becomes a `request_open/3`.
`ProjectFlow.request_open/3` runs the open OFF-PROCESS through `EvoDash.SafeCall.start` with `{:workspace_opened, seq, node, result}` and sets `workspace_open_requested` + `workspace_open_seq` + `remote_project_loading`; a spawn failure flashes and sets no marker.
`ProjectFlow.request_open/3` (and its non-binary fallback) drops the one-shot `@create_intent` on EVERY outcome that starts no resolution — a blank or non-binary value, the connection gate, a pending remote target, an active remote gate, and a `SafeCall.start/4` that could not spawn — so the intent is per create ATTEMPT, never a page-level flag, and a gated/refused create can never be replayed as a create by a later open.
The intent is left in place only for an open that is actually in flight (the `workspace_open_requested == trimmed` no-op included), because that open is the only path that reaches `activate/2` and consumes it.
`WorkspaceEdit.resolve_open/2` is the body: a workspace point resolves to its entry; a project point or an absolute OS path goes through `NodeContext.workspace_for_path/2`, and on `{:error, :not_found}` it registers the repository with `NodeContext.link_project/3` (a `vct:///projects/<n>` point kept as INTERNAL registration only), creates the workspace with `NodeContext.create_workspace/5` and re-resolves; a member path therefore opens the workspace that already owns it.
`ProjectFlow.activate/2` is the pure activation every result funnels into: `active_project_path` becomes the workspace point, `active_project` becomes the display-only `%{name:, point:, path: nil}`, the workspace inputs and palette assigns reset, the GitHub state resets through `GitHub.maybe_reset(socket, true)` (state AND request scopes), a genesis task mode settles to `evolve_simple` (`TaskSubmit.settle_ui_mode/2`, because a workspace can never scaffold a repository), and only a LOCAL node with a resolved primary member refreshes `genesis.toml` through `Project.refresh_config/2`.
`?project=<absolute path>` in `handle_params/3` resolves to that path's workspace (`activate_selection/2` → `maybe_request_open/2`), so a bookmarked repository path or a member path lands on the workspace overview; a missing directory flashes the caller's own message ("Directory does not exist: %{path}. Create a new project instead?" from `open_project/2`, "Directory does not exist: %{path}" from `select_project/2`).
`ProjectFlow.create_project/2` → `create_local_directory/1` (local only) creates the directory, adds the "Project created" info flash and then follows the same open path.
`ProjectFlow.normalize_project_path/1` / `normalize_remote_project_path/2` expand and slash-normalize the input before any check, `absolute_path_for_node?/2` decides whether a loaded link matches the viewed node, and `link_point_for/2` is the PURE point lookup over an already-loaded roster.
`ProjectFlow.overview_url/2` builds the workspace overview URL for a point.

### Inline Project Settings

`ProjectComponents.project_settings_tab/1` (the `#workbench-task-settings` disclosure body, also the settings-window iframe body — `project_settings_body/1` is shared) and `project_settings_panel/1` render `ProjectSettings.tab/1` / `panel/1`.
`ProjectSettings.link_identity/1` (`#project-link-identity`) shows the workspace point, and `ProjectSettings.body/1` carries the editable details after it: `#project-workspace-details` → form `#workspace-details-form` with `phx-change="workspace_details_input"` and `phx-submit="save_workspace_details"` around `#workspace-name-input` and `#workspace-description-input`, plus a permanent note that the point/slug is immutable.
`handle_event("save_workspace_details", …)` calls `WorkspaceEdit.save_details/5` off-process: a blank name answers `{:error, :invalid_name}`, an unchanged name only writes the description, and a real change renames the workspace.
The ordered MEMBER editor is `#project-workspace-members`: one row per stored ref carrying `data-workspace-member-id`, a role badge, the resolved path and a `data-workspace-missing` state, with `move_workspace_member` (up/down, `Workspace.move/3` order arithmetic), `remove_workspace_member` and the `#workspace-no-members` empty state.
Adding a member uses form `#workspace-member-add` with `#workspace-member-input` (`phx-change="workspace_member_input"`, `phx-submit="add_workspace_member"`): the value is an absolute path or a VCT point, `Workspace.member_ref/2` refuses a workspace with `{:error, :member_is_workspace}` and a blank/garbage ref likewise.
Every editor write runs through the private `spawn_workspace_edit/3`: it bumps `workspace_save_seq`, sets `workspace_saving`, spawns `SafeCall.start(self(), {{:workspace_saved, seq, node, point, action}, result}, …)` and the result arm clears the marker; a failed spawn flashes "Could not save the project. Try again."
The `{:workspace_saved, …}` handler applies the authoritative entry reload and flashes the outcome (`Workspace.error_message/1` for the mapped refusal), and `workspace_saving` disables the editor for the duration.
The settings window is the SAME body in place (`/settings/window` iframe) — there is no second edit surface.

### Task form & task submit

The composer's `#task-form` carries the workspace point as its `:path` (`DraftScope.exec_path/1`) and stamps the same point into `scope_token`, so a task launched there runs in the workspace node.
The ordered member roster is READ-ONLY from the workspace entry: the composer shows the workspace name and its members, and no form control adds, removes or reorders them.
`TaskSubmit.build_opts/6` refuses an empty workspace with `{:error, :no_resolved_members}` (the page flashes `Workspace.launch_error_message/1`) and never emits `:foreign_repos`.
`TaskSubmit.settle/2` and `settle_ui_mode/2` force evolve for a workspace point — `{:genesis, _}` and any `"genesis…"` mode become `{:evolve, "simple"}` / `"evolve_simple"` — and `build_opts/6` re-applies the settle as defense in depth, so a crafted or restored genesis submission is settled rather than rejected.
`:node_path` is the workspace-relative context-tree starting node (evolve only), and `:starting_commit`/`:resume_from`/`:archive`/`:build_system` keep their existing threading.
`TaskSubmit.mode/1` maps `"genesis_new"`/`"genesis_existing"`/`"evolve_simple"`/`"custom_agent"` to `{task_type, core_mode}` with `{:evolve, "simple"}` as the fallback, and `LaunchOptions.apply/2` is the ONE final policy gate (owned ready bundle, no pending restore, explicit model spec or Auto, custom agent, nondefault quality, explicit `:persistent_state`).
`handle_event("task_submit", %{"prompt" => prompt, "mode" => combined_mode})` matches STRICTLY on both keys: it refuses a pending remote target, a nil path and a custom-agent mode without an agent, then hands off to `do_task_submit/4`.
`do_task_submit/4` bumps `task_launch_seq`, sets `task_launching`, spawns `SafeCall.start(self(), {:task_started, seq, task_type}, …)` (local `TaskRegistry.start_task/2` or remote `NodeContext.start_task/3`) and lets the seq-guarded ack own the flash, the post-launch reset and `push_event("clear_prompt", %{})` — so a refused launch leaves prompt, staged attachments and form intact.
Launch refusals carry their own flash lines: `:attachments_over_cap`, `:no_task_model` ("Configure a model on this server before launching a task."), `:vct_link_unresolvable` (`Workspace.error_message/1`) and `:no_resolved_members` (`Workspace.launch_error_message/1`).

### Overview

`Overview.visible?/1` renders `#workbench-project-overview` for a selected workspace while the connection gate is inactive, the workbench is not idle, a selection exists and the URL carries no compose intent.
`Overview.compose_task?/1` expresses the explicit composer step (`wb_task=1`, a non-blank `resume_from` or `starting_commit`, or a restored browser draft) and `#overview-new-task` patches to `/projects?project=<exec_path>&wb_task=1` through `WorkbenchComponent.navigation_path/3`.
`Overview.scope/1` is ONE shape describing the selection — `%{kind, name, path, point, node_label, exec_path, members, missing, available?}` — with `exec_path` the admission value (a workspace's own point) and `path` nil for a workspace.
`Overview.member_options/1` is the read-only list the member links validate against, `missing_refs/1` the unresolved refs, and `#overview-no-members` prompts the user to add a repository when the workspace resolves none (an honest non-error note, never an empty success state).
The render shows the identity rather than hiding it: `#overview-title` (`data-overview-name`), `data-overview-description`, `data-overview-kind`, `data-overview-meta`, `data-overview-path`, `data-overview-point`, `data-overview-node`, `data-overview-head`, per-member `data-overview-member` / `data-overview-missing` rows and `data-overview-task-id` on recent-task rows.
`a#overview-chat-assistant` uses `Overview.assistant_path/1` (`/assistant?wb_project=<workspace point>&wb_draft=<24 lowercase hex>[&node=]`, draft id minted once per `handle_params/3` run by `Overview.draft_id/0`), and a disabled variant plus `#overview-assistant-project-picker` guidance covers the unconfirmed case; `Overview.default_draft_path/1` adds the automatic-open guards.
`Overview.workspace_token/1` / `token/1` answer the workspace point for the current selection and `workspace_slug/1` its slug.
Recent activity and the git identity are read OFF-PROCESS: `Overview.maybe_spawn/1` spawns `Overview.load/2` (the `:projects_overview_runner` seam through `EvoDash.Seam.get/2`) via `SafeCall.start/4` behind `overview_load_seq`, so the payload arrives NESTED as `{{:overview_loaded, seq, node, path}, %{git:, tasks:}}` and is accepted only for the current seq, node and `exec_path`.
A workspace point owns no git repository: `load/2` answers `git: nil` and reads the recent task summary rows recorded against the POINT itself (`list_tasks_page/2` with `project_path: point`, at most five) inside the same boundary, because a workspace task's `project_path` IS its point.
Each half is its own `SafeCall.run/1` (a missing repository never hides the task list and vice versa) and an unavailable or empty half is OMITTED from the render, so an error state is never a spinner or a placeholder.
`PhysicalPath.maybe_spawn/1` reads the point's physical path separately (`{:physical_path_loaded, seq, node, point}`, seq + node + active-point guarded, nil on failure) for the identity rows and the composer.

### GitHub

`GitHub.maybe_check/1` detects the upstream of the PRIMARY member's resolved repository path (the workspace's default repository), falling back to a non-`vct:` `active_project_path`; no resolvable primary means no GitHub affordance at all.
`GitHub.maybe_reset/2` is the module's ONE reset of that state, run by `ProjectFlow.activate/2` on every selection activation: it clears the upstream/issues state AND every request/scope key the module sets — `:github_status_request`, `:github_issues_request`, `:github_fix_request` — so a request spawned for the previous selection can never make a later async answer look current.
A node switch owes the same call (a request scope also carries the target id and the selection), so any surface that drops per-node GitHub state uses `maybe_reset(socket, true)` instead of an inline list of assigns.
Those three keys carry the spawn-time `{ref, target_id, selection}` scope that `current_request?/5` matches, and a cleared key (`nil`) fails the match, so the corresponding stale result is dropped instead of applied.
A same-selection re-activation (`maybe_reset(socket, false)`) keeps the resolved status, the open modal and the in-flight scopes untouched.
The flows are the same async seams as before — `:github_runner`, `:github_issues_runner`, `:github_issue_markdown_runner`, resolved at spawn time through `EvoDash.Seam.get/2` — and their replies carry an opaque request-scoped envelope (`{:github_request, scope, result}` family) validated against target, BEAM node, path and request identity.
A per-issue Fix starts an `:evolve` task with `DraftScope.exec_path(selection)` as the path and `LaunchOptions.apply/2` as the policy gate, i.e. the SAME launch path as a normal submission.
The modal is `GitHubComponents.issues_modal/1` with `filter_state/2` (`open`/`closed`/`all`), and `open_modal/1` / `close_modal/1` / `fix_issue/2` are the page events.

### The Rule — nothing in the LiveView process blocks

The umbrella-wide contract (spawn-only-when-connected, `EvoDash.SafeCall` as the ONLY boundary, the NESTED-tag message shape, seq/node stale guards) lives in `../CONTEXT.md` §"Async data-load & exit-safety contract".
Page-specific: the reads (`NodeContext.workspace_entries/1`, `list_task_ids`, `get_task_lite`, `get_resolved_config`, `list_custom_agents`, `workspace_for_path/2`, `physical_path/2`, remote RPCs) never run in a LiveView callback — they run inside a supervised `EvoDash.TaskSupervisor` child, `SafeCall.run/1`-wrapped there, with the result `send/2`-ed back.
`AsyncLoad.handle_result/5` returns `{socket, applied?}` and consumes the batch `{:async_project_load, node, prev_node_id, path, results}`, applying it only for the current `projects_load_seq`, target id, node and `active_project_path`, else answering `{socket, false}` with `ModelSelectionScope.settle_dropped/2`.
Instant click mutations whose effect must be observable immediately (`clear_finished_tasks`, `delete_task`, `cancel_task`) stay synchronous but `SafeCall.run/1`-wrapped, and `delete_task` / `forget_project` are optimistic + fully async (`{:projects_forgotten, seq, node, result}` with the `{:vct_updated, node}` broadcast as backstop).
Slow writes use the async write path: bump a monotonic seq (or record the picker id in `:attach_pending`), set its marker, spawn with `SafeCall.start/3,4`, then apply the result in a seq-marked or marker-gated handler that clears the marker.
A purely-instant validation failure stays synchronous and owns its own flash (`:attachments_over_cap`, a missing custom agent, a stale-model `{:error, reason}`, a failed `SafeCall.start` itself), and a failed spawn clears nothing it never set, so no affordance can be wedged.
`{:vct_updated, node}` delegates to `reload_vct/1`, which bumps the project seq and re-reads the roster off-process, keeping the current list on an error; it is deliberately NOT debounced.
`{:node_selected, id}`, `{:remote_connection_status, _, _}`, `{:remote_connect_result, …}` and `{:node_aware_active_tasks, …}` are handled by `NodeAware` (the page forwards them), and `:node_aware_reload_tasks` re-reads `genesis.toml` only when its mtime changed, spawns the notification scan and reloads the sidebar before clearing the pending flag.

### Async message inventory (page-specific)

`{{:task_started, seq, task_type}, result}` — from `do_task_submit/4`; seq-guarded (`task_launch_seq`); success runs the post-launch pipeline (started flash, sidebar assign, form defaults, cleared staged attachments, persistence, prompt clear), errors flash.
`{{:command_result, seq, project_root, node, command}, result}` — from `run_command` under `Commands.run/2`; seq + `active_project_path` + node guarded; clears `command_running` and flashes success, a non-zero exit or the raised error through `Commands.truncate_output/1`.
`{{:attachment_loaded, picker_id, path, kind}, result}` — from `AttachFile.start_text_read/3` / `start_binary_read/4` (a plain `send/2`, hence the doubly nested tag); dropped unless that picker id is still pending, so a file is never appended twice.
`{{:workspace_opened, seq, node, result}}` and `{{:workspace_saved, seq, node, point, action}, result}` — the open and the editor writes; seq + node (+ point) guarded, clearing `workspace_open_requested` / `workspace_saving`.
`{:async_project_load, node, prev_node_id, path, results}` — the batch loader (connected mount, node/selection change, a node-matching `{:config_reloaded, …}`); applies agents, the canonical picker bundle and the workspace roster, reconciles the selection unless a newer interaction owns it, unions terminal ids and marks notification readiness.
`{{:overview_loaded, seq, node, path}, result}` and `{{:physical_path_loaded, seq, node, point}, result}` — the overview and physical-path reads described above.
`{:config_reloaded, node, dir, generation}` — node + connection-gate + `pending_remote?` screened, and `dir` must equal `EvoGit.Config.config_dir()` resolved AT HANDLER TIME (a foreign dir belongs to another instance and skips both the batch spawn and `:load_config_status`); `{dir, generation}` is stamped so a repeat or OLDER generation cannot pile up batches.
`:load_config_status` — the deferred LOCAL `config_status()` read (config.toml + credentials.toml), sent from mount and every applied config reload, so the warning banner never delays first paint.
`{:task_notifications, seq, node, result}` and `{:task_history_cleared, seq, node, result}` — seq + node + `current_node_id == nil` guarded, LOCAL context only.
`{:directory_picker_result, picker_id, result}` — a FILE picker only STARTS the async read (seeding `:attach_pending`); a project-path picker answers synchronously through `push_event "picker_result:<id>"` with the path, `cancelled` or `unavailable`.

### Model selection, batch & loading state

The picker bundle, the custom-agent roster and the workspace roster arrive in the SAME batch: `AsyncLoad.maybe_spawn/2` marks `model_selection_ready?: false` before spawning and `AsyncLoad.default_batch/6` is the ONE call site of `Project.load_model_selection/2`.
`@model_selection_ready? == false and is_nil(@model_selection_error)` is the ONLY loading state: the composer renders `#model-selection-loading` (`role="status"`, `launch_disabled`) with `#model-selection-loading-retry` (`retry_model_selection`, disabled on a pending remote target or an active gate), so it is always escapable.
Readiness goes false in `AsyncLoad.maybe_spawn/2`, `ModelSelectionScope.invalidate/2` and `StatePersistence.clear_node_state/1`, and true ONLY in the batch's `apply_model_selection` arm for a valid bundle at the owning scope.
A dropped batch result never leaves loading without an error (`:model_selection_pending_remote` or `:model_selection_superseded`), a batch without a `:model_selection` key settles as `:model_selection_missing`, and failures preserve `selected_model_spec` / `pending_model_selection` with no reconciliation.
`change_model_selection/2` must obtain its bundle through `ModelSelectionScope.bundle/1` and swallows every `{:error, _}` as a no-op; the error banner `#model-selection-error` is the visible, retryable path and never becomes a silent Auto.
Recovery paths, no polling: a later `handle_params/3` run, `retry_model_selection` from either affordance, or a node-matching `{:config_reloaded, …}` broadcast.
`retry_model_selection` IS a fresh read (its task carries no `:memo_config_resolve` entry) and is also the client edge pushed by the `Workbench` hook when the settings-window iframe closes on a page carrying `[data-task-draft-scope]`.

### State persistence, draft scope & notifications

Browser persistence is `sessionStorage` ONLY (never `localStorage`), owned by the `StatePersistence` JS hook on `#dashboard-root` with the key shape `dashboard_state:` <> `Jason.encode!([node, token])` (`DraftScope.store_key/2`).
`StatePersistence.draft_scope/1` is the ONE scope computation: the opened workspace's point (`overview`-selected or a workspace point in the URL/reconnect `"project"` value), else `ProjectFlow.link_point_for/2` over the loaded roster, else the raw absolute path — all resolved without a store or RPC read on the render path.
`data-task-draft-scope` carries that token (so a workspace draft renders `vct:///workspaces/<slug>`) beside the legacy `data-task-draft-project`, and `scope_token` rides both `persist_state` and the merge-only `persist_model_selection`.
`maybe_persist_state/1` pushes the whole form snapshot (form fields incl. `project`/`scope_token`/`task_mode`/`task_prompt`, the `node_path`/`starting_commit`/`resume_from` trio, the advanced/project-settings/archive toggles, `persist_agent_state?`, `node` and `model_selection_state/1`) and fires only on server events — activation alone pushes nothing.
`restore_state` gates on `(params["node"] || "local") == (current_node_id || "local")`, restores provider/model/reasoning through `maybe_restore_model_selection/2` (a restore arriving before an owned ready bundle becomes `pending_model_selection`), and reopens the selection only while none is active, with URL `starting_commit`/`resume_from` winning over saved ones.
A node switch clears projects, bundle, picker projections, selection, scope, error, readiness and pending restore (`clear_node_state/1`) before fetching the new node.
Notifications are LOCAL-context only: `notified_task_ids` is a `MapSet` seeded from the store when `notified_task_ids_ready?` is false, detection is skipped entirely while not ready, and each applied reload spawns ONE `Notifications.spawn_scan/4` whose new ids become one `push_event "task_notification"` each.
`clear_task_history` flips readiness false before clearing (so the in-flight window cannot notify) and restores it on arrival, error included.

### Attachments, commands & project-config freshness

Attachments are read on the LOCAL filesystem through `AttachFile`: a text file appends its content to the prompt as a Markdown block, an image/audio file stages as a capped entry, at most the picker's cap per message, and a failure flashes "Failed to attach file: …" with `%{error: true}`.
The instant half of a pick only validates (the manual path's `File.regular?/1`) and refuses a capped binary pick via `AttachFile.count_cap_reached?/1` + `push_count_cap_error/2`; a node-context change clears `:attach_pending` with `:file_pick_bases` / `:staged_attachments`.
`Commands.lookup/2` resolves a project command (unknown → "Command not found: …") and `Commands.run/2` executes it in a supervised child with a 30 s timeout and a 2 000-byte output cap; `:command_running` plus the "Running '<cmd>'…" info flash is the only in-flight feedback.
For local projects the page keeps the parsed `genesis.toml` (`project_config`, `worktree_script`, `commands`) beside `:project_config_mtime`; `Project.refresh_config/2` re-parses only when forced (opening Project Settings always shows current settings) or the mtime differs, so a task-broadcast debounce costs one `File.stat/1`.
A REMOTE workspace's `genesis.toml` lives on the other host, so the local re-read skips `remote?` and that config arrives with the batch result; `AsyncLoad` never represents remote config freshness with a local mtime.
`EvoGit.Config.resolve/0` runs in the LiveView process only from the mount memo (`Process.put(:memo_config_resolve, …)`, read solely by the batch task's picker load) and the deferred `:load_config_status` handler; every picker/custom-agent read happens inside the batch task, and this node makes NO `reload_config`-family call.
No `File.read`/`File.stat`/`File.exists?` of `config.toml`/`credentials.toml` and no config-path computation exist in this subtree — the only filesystem reads are `genesis.toml`, `agents.toml`, the `project_config_mtime/1` stat and the mode-detection `CONTEXT.md` check.

## Constraints

- No blocking call in any LiveView callback: reads go through a supervised `EvoDash.TaskSupervisor` child (`SafeCall.run/1` there, result `send/2`-ed back), slow writes through `SafeCall.start/3,4`, and instant mutations through `SafeCall.run/1` — never a bare store or RPC call.
- Every new async message needs a unique tag, a monotonic seq assign when more than one can be in flight, and a node (+ context, e.g. point/task id) stale guard; never apply a result keyed only by "latest".
- `try/rescue` is an anti-pattern here; the ONE justified use is `Commands.run/2` (`System.cmd` runs arbitrary project-config shell commands) and it carries an inline justification comment.
- No `String.to_atom/1` / `String.to_existing_atom/1` on client input — whitelist maps only (palette modes, quality levels, workspace member refs, picker ids).
- User-facing strings are `gettext`-wrapped, with a Chinese comment beside a string whose meaning needs anchoring for the translator (`vct` point, slug, member role, primary); never run gettext extract/merge during feature work.
- Keep the stable DOM/event ids: `data-task-draft-project`, `data-task-draft-scope`, `#task-form`, `#task-launch-button`, `#project-omnibox`, `#project-palette`, `#overview-*`, `#project-workspace-*`, `#workspace-*`, and the `open_workspace` / `forget_project` / `save_workspace_details` / `add_workspace_member` / `remove_workspace_member` / `move_workspace_member` events.
- Keep `projects_live.ex` from growing: new loaders go into `async_load.ex` / `notifications.ex`, pure payload building into `task_submit.ex` / `launch_options.ex`, palette arithmetic into `palette.ex`, workspace helpers into `workspace.ex` / `workspace_edit.ex`, shell execution into `commands.ex`, and anything else into a new small support module.
- Module files stay under ~1000 lines — extract a module instead of growing the page or an existing helper.
- No polling: all PubSub handling stays node-filtered through `NodeAware.event_from_current_node?/2`, and the 300 ms debounce is the only coalescing mechanism.

<!-- genesis:local -->

## Local — page test inventory

Tests live in `test/evo_dash_web/live/projects_live/` plus the page-level suites in `test/evo_dash_web/live/`; cadences, fixtures and seams are in `test/evo_dash_web/live/CONTEXT.md`.
`projects_live_test.exs` drives the real store — assertions use `wait_assigns(view, predicate)` and workspace fixtures are VCT links (`Helpers.seed_project/2`, `Helpers.clear_projects/0`, `Helpers.wait_for_projects/2`).
`projects_workbench_test.exs` pins the composer/task-form DOM contract and the workbench page metadata (`data-workbench-compose`, `data-task-draft-*`); `projects_workbench_workspace_test.exs` the workspace selection shell attrs; `projects_workbench_git_test.exs` the Git pane receiving only a real OS path.
`workspaces_test.exs` pins the palette rows, `Palette` arithmetic and the `open_workspace` navigation; `workspace_entries_test.exs` the batched roster read and the entry shape (`members`/`missing`/`nested`).
`task_submit_workspace_test.exs` pins `settle/2` / `settle_ui_mode/2` and that the payload carries the workspace point and NO foreign repos; `launch_options_test.exs` the launch policy (owned bundle, pending restore, custom agent, quality, `:persistent_state`).
`overview_test.exs` pins `visible?/1`, `compose_task?/1`, `scope/1`, `member_options/1`, `assistant_path/1` and `load/2`; `physical_path_test.exs` the seq/node/point stale guards and the nil-on-failure behaviour.
`async_load_selection_test.exs` pins batch application and the dropped-result guards; `model_selection_persistence_test.exs` the canonical selection persistence; `state_persistence_test.exs` the draft-scope identity and restore rules; `config_reload_scope_test.exs` the config-dir ownership and generation guard.
`project_flow_test.exs` pins path normalization, `link_point_for/2` and the activation/open flows; `remote_view_test.exs` the shared `task_configuration/1` body and the remote states; `inline_settings_test.exs` the Task Options / Project Settings inline disclosures; `shared_composer_test.exs` the shared composer surface.
`seam_scope_test.exs` pins `EvoDash.Seam.get/2` / `EvoDash.Test.Seam.put/2` chain scoping; `project_test.exs` the pure project/path helpers.

### Projects parent resume and target-identity gotchas
`ProjectsLive.handle_params/3` derives `remote?` only from BEAM-node inequality, while project activation selects the remote path by non-nil target id, so a connected target aliasing the local BEAM follows inconsistent branches.
A resume request (`?resume_from=<id>`) captures its starting commit and its model selection from the source task through node-aware reads guarded by task id and BEAM node; a same-BEAM target switch can therefore leave the restored prompt/starting-commit in place, so a switch clears the form state as a whole.
