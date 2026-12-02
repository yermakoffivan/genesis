# ProjectsLive support

## Intent
These modules support `EvoDashWeb.ProjectsLive`: workspace selection and overview, Workspace Settings, task composition and launch, and node-aware loading.
A workspace groups one or more projects and is one selection and one task and draft scope; its `vct:///workspaces/<slug>` point is the execution value, not a member's OS path.
The LiveView orchestrates the surfaces, while `EvoDashWeb.WorkspaceSettingsComponent` owns the workspace editor and its draft state.

## Routing Table
| Module | Responsibility |
|---|---|
| `workspace.ex` | Total workspace entry readers, primary member, member ordering, slug reading/validation (`slug/1`, `valid_slug?/1`) and error copy |
| `workspace_edit.ex` | Off-process workspace open and write API used by `ProjectFlow` and `WorkspaceSettingsComponent`, including the slug-moving `save_details_with_slug/6` |
| `project_flow.ex` | Normalize paths, open a workspace, scope and retire pending requests, activate a selection, and produce selection URLs |
| `palette.ex` | Palette mode, selection arithmetic and key handling |
| `overview.ex` | Overview component, workspace identity and scope, Settings and Assistant URLs, recent-task and git loader |
| `remote_view.ex` | Shared Task Options and remote connection states |
| `async_load.ex` | Scoped grouped node inventory and composer picker loader |
| `state_persistence.ex` | Draft token and session-storage payloads, picker restore and node-switch reset |
| `model_selection_scope.ex` | Picker ownership `{target_id, beam_node}`, readiness and pending-target guard |
| `project.ex` | Picker bundle, mode detection, path suggestions, editor config reads and task notification copy |
| `events.ex`, `events/project.ex`, `events/task.ex` | Page event routing, workspace/palette and node interaction, and composer/task events |
| `info.ex` | PubSub, async continuations and workspace-save chrome refresh |
| `task_submit.ex`, `launch_options.ex`, `assigns.ex` | Pure task shaping, launch policy and form defaults |
| `attachments.ex`, `attach_file.ex` | Composer attachment dispatch, supervised reads, text and binary staging |
| `commands.ex` | Editor command lookup and bounded off-process execution |
| `fix_issue.ex`, `github.ex` | Shared GitHub launch and pure display helpers; UI state belongs to `WorkbenchGitHub` |
| `physical_path.ex`, `notifications.ex` | Scoped point-to-physical-path lookup and local task notifications |
| `../projects_live.ex`, `../projects_live.html.heex` | Parent (outside this node): route params, page assigns and render branches |
| `../../components/workspace_settings_component.ex` | Sibling (read-only): editor load/save/command and member directory picker |
| `../../components/project_components/`, `../../components/task_form_components.ex` | Siblings (read-only): editor and palette function components, composer markup |

## API Surface
### Selection and settings
`Workspace.entry/2` normalizes the page entry to `%{slug, name, description, point, path, members, missing, nested}`; the first stored member is primary and unresolved refs stay in `missing`/`nested`.
The name, description and slug are editable, and views use `Workspace.display_name/2` for fallback text.
`Workspace.slug/1` is the point's last segment (an entry map or a bare point; nil/non-binary/blank → nil) and `Workspace.valid_slug?/1` is the ONE slug rule: one canonical VCT segment, trimmed, no `/` or `\`, no whitespace, not `.`/`..`, no control characters.
The display name never moves the point; a slug change moves it only through `WorkspaceEdit.save_details_with_slug/6` → `NodeContext.change_workspace_slug/3` (name/description are saved first against the CURRENT point, and an unchanged slug answers that result).
The slug rules apply to a slug the user actually CHANGES only: a missing draft or a trimmed value equal to the current slug is never validated, so a legacy workspace whose slug carries spaces (creation derives the slug from the display name) stays editable; a real change is validated before any write.
`ProjectFlow.open_workspace/2` checks the loaded roster; `request_open/3` handles an OS path or project point through a supervised `WorkspaceEdit.resolve_open/2` call.
`WorkspaceEdit.resolve_open/2` finds the owning workspace before linking a repository or creating a workspace; it returns `{:ok, entry}` or `{:error, reason}`, never a socket.
`ProjectFlow.activate/2` assigns the workspace point, display identity and settled task mode without reading the primary member's config.
`ProjectFlow.selection_url/2` retains the Settings surface for explicit workspace selection, while `overview_url/2` always targets the overview.
`Overview.settings?/1` identifies `live_action: :settings` independently of node readiness, and `Overview.settings_path/1` builds `/projects/settings?project=<selection>[&node=<id>]` without composer or Assistant parameters.
`#overview-project-settings` and the no-members `#overview-add-repository` action link to that URL; `toggle_project_settings` exists only as a guarded patch for the shared task form's Add repository action.
The parent keeps the remote and pending-target gates ahead of the Settings editor, mounts it for a settled workspace `point` along with `node`, `node_id`, and display flags, and passes `notify={:workspace_settings_saved}` with `dialog?={false}`.
The detached Workbench sidebar and the overview link to the same routed Settings editor rather than mounting a second editor.
The editor owns details drafts, ordered member mutations, the member picker and async reads of the primary member's `genesis.toml`, worktree-init script and commands via `Project.load_project_config/3`.
For a save on the still-selected workspace and usable node, `Info` sends `{:vct_updated, node}` to the current LiveView mailbox so the refresh does not depend on a remote broadcast reaching this dashboard.
`LiveHooks.WorkbenchPage` handles that message first, forwarding to the checked shell binding and refreshing the routed GitHub owner; `Info` only reloads its scoped roster off-process.
The roster supplies overview name, description and members; its refresh also updates the copied active display name without reactivating the selection or touching editor or composer drafts.
A save that moved the point answers as a slug change, so the editor clears its drafts and sends `{{:workspace_settings_saved, :slug_changed}, node, new_point}`: the HOST sets the visible `put_flash(:info, gettext("Workspace slug changed."))` and then navigates to `/projects/settings?project=<new_point>[&node=<id>]` for a usable node (the old point no longer names the workspace), and ignores an unusable one.
`RemoteView.task_configuration/1` renders per-run Task Options only; neither the editor nor a workspace settings disclosure flag belongs to the composer.

### Navigation, restore and async ownership
`Overview.visible?/1`, `compose_task?/1` and `default_draft_path/1` cannot open overview, composer or Assistant on Settings; composer and Assistant links belong to the overview.
The parent assigns the new node, `current_path`, and reconnect params, calls `ProjectFlow.discard_stale_open/1` before activating the URL selection, and reuses the route path for node reconnect patches.
An open request is stamped with sequence, node target, route and selection plus the normalized requested value; a canonical patch requires a resolved workspace point.
The canonical composer patch keeps `wb_task=1` and carries explicit `starting_commit`, `resume_from`, and `wb_git_branch` from the latest URL for the resolved selection, never from restored form fields.
A canonical patch from Settings stays on Settings and carries only the workspace point and optional node.
`AsyncLoad.maybe_spawn/2` scopes batch replies to generation, node/target, action and selection; Settings inventory skips auto-activation and picker/task-mode application.
An intervening roster refresh supersedes only the `:projects` field of an in-flight stamped batch, leaving its other results intact; legacy payloads without a roster sequence still apply as before.
The parent requests a new batch on crossing the Settings boundary even when node and selection stay the same, so the composer restores a valid node-owned picker on return.
`StatePersistence.draft_scope/1` computes the per-node token without I/O: workspace point, loaded path-to-point mapping, or a raw OS path while unresolved.
Session storage is keyed by `{node, token}`; activation alone does not persist, and Settings ignores browser restores and suppresses full and model-only draft writes.
Settings ignores queued composer starts, submissions and attachment work, and a task launch reply clears the form only when its submitting navigation draft id still matches.
The parent invalidates pending composer attachment markers on Settings entry, and `Overview.draft_id/0` supplies the per-navigation identity used by Assistant links and launch acknowledgement guards.
The overview loader is off-process and derives recent rows from the workspace's point; workspaces do not own a git checkout, and the Git pane never receives a VCT point.
`TaskSubmit.build_opts/6` settles workspace mode to evolve, refuses workspaces without resolved members and never includes `:foreign_repos`; `LaunchOptions.apply/2` is the final bundle/readiness/restore policy gate.

## Constraints
- Store and RPC reads stay out of LiveView callbacks; use a supervised `EvoDash.TaskSupervisor` child with `EvoDash.SafeCall`, or the component's own async boundary.
- Tag async replies with monotonic generation and node plus relevant context; do not accept replies keyed only by “latest”.
- Use whitelists for client values and `gettext` for user-facing copy; do not extract or merge catalogs for feature work.
- Workspace editor events target `@myself` and are never routed through page handlers; `ProjectComponents.project_settings_body/1` is the shared markup source and requires that target.
- `Project.load_project_config/3` is the editor's facts reader, not a page-owned settings cache; global config status and node picker reload are separate.
- Keep stable project and draft identity attributes and the `#overview-*`, `#project-workspace-*`, and `#workspace-*` selectors; keep each support file under roughly 1,000 lines.
- See `../CONTEXT.md` for the async and exit-safety contract and `docs/workspace-model.md` for the model.

## Known Issues
`PhysicalPath` still reads one path per `{node, point}` although no page template consumes the result.
Native composer attachment picker replies use stable picker IDs, not per-open generations; a dialog reply after returning from Settings cannot be identified if a new pick reuses its ID.
The right dock's two identities come from `Overview.workbench_project/1` and `Overview.git_project/1`, which read the SELECTION only (never the tab, the composer or the draft): the workspace POINT scopes History and the top-bar label, while Git takes the PRIMARY member's OS checkout, so a workspace offers both controls on every tab (overview, new task, settings) and neither ever receives a `vct:` value.
The dock's availability is recomputed client-side from routed-page metadata (`data-workbench-project`/`data-workbench-git-project` in the `Workbench` page snapshot, `syncHistoryPanel`'s `available = !pending && Boolean(this.project)`); those scalars are identical on every tab of a selection, so a tab switch never changes the dock's scope.
<!-- genesis:local -->
## Test Strategy
Page and support suites live in `apps/evo_dash/test/evo_dash_web/live/` and its `projects_live/` subtree; see that test context for seams, store fixtures and waiting helpers.
Overview coverage exercises link generation, selection and no-members states; workspace editor scenarios exercise the dedicated route and its save-to-chrome refresh independently of Task Options.
Use stale-result tests for path resolution across route boundaries, pending remote targets and launch acknowledgement ownership; draft isolation tests should cover both same-workspace and different-workspace Settings navigation.
