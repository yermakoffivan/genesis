# Workspace Model — a project is a workspace of git repositories

Status: **implemented.**
This record defines the current model in which a project IS a workspace: one or more real git repositories behind one editable project name, executed as ONE agent scope.
A workspace point is a writable multi-repository run; no point is executed as a read-only virtual node.
`docs/virtual-tree.md` stays authoritative for the `vct:///` namespace, storage and materialization.
`docs/vct-links.md` §6 covers workspace execution and §8 the `foreign_repos` removal.
Read this before changing the workspace surface, task admission, the runtime phases, the sandbox spec, a role prompt, the review surface, or anything that reads `foreign_repos`.

## 1. The model

| Concept | Definition |
|---|---|
| workspace | the project unit: one immutable `slug`, one editable display `name`, optional `description`, and an ORDERED member list of at least one git repository |
| member | a real git repository in a workspace; carries an `id`, one `role`, an optional `point` (`vct:///projects/<n>`), and an absolute `path` |
| primary member | the one member whose stored `role` is `"primary"`; the workspace's default repository for single-repository facts (top-level `commit_sha`/`branch_name`, PR/review actions, primary-scoped settings) |
| project point | `vct:///workspaces/<slug>` — the workspace's link point and the one task/session admission value |
| physical path | `<data_dir>/vct/workspaces/<slug>` — a real directory holding one symlink per RESOLVED member, named by member id |

- Primary is a STORED role, not a position. Exactly one member carries `role: "primary"`; creation assigns it to index 0, `add_workspace_member/3` always creates role `"member"` even at `position: 0`, and `reorder_workspace_members/2` changes order only and never roles. A removal promotes the first survivor (`ensure_primary/1`), so the one-primary invariant always holds. Task-level single-repository actions use the stored primary, which sits at position 0 only until an edit moves it.
- Member `id`: a stored id is kept verbatim on read. Otherwise the id is derived from the member link's OS-path basename, else the ref's path basename, else the point's last segment, sanitized (`/`, `\` → `-`, control characters stripped, blank/`.`/`..` → `"member"`) and deduped `-2`, `-3` … in stored order within ONE workspace. Ids may repeat across workspaces, and materialization uses the first occurrence. A caller-supplied `"id"` or `"role"` in a create ref is ignored.
- `name` defaults INSIDE `create_workspace` when it is blank or nil: the first member's resolved repository basename, else the ref's path basename, else the point's last segment, else `{:error, :invalid_name}`. Renaming changes `name` only — never the point, the storage keys or the drafts.
- `slug`: `opts[:slug]` when given (it must be a valid path segment, else `{:error, :invalid_slug}`), else `Table.point_segment(display_name)` — a sanitizer, not a slugifier (`/`, `\` → `-`, control characters stripped, trimmed, `""`/`"."`/`".."` → `"project"`, no downcasing).
- Member `point`: any parseable `vct:///…` point that is not a workspace point (a workspace point is refused as `{:member_is_workspace, point}`). At least one of point/path must be present, and a blank or relative path is `{:invalid_member, ref}`.
- Create is a SLUG-KEYED idempotent upsert: an identical payload is a no-op, a different payload replaces the row in place at the same list position while keeping `last_opened_at`, and a new slug appends. Re-running creation is safe.
- Backfill of pre-existing project links runs ONLY from `EvoGit.VCT.init/1` (`EvoGit.VCT.Backfill.plan/1`, `apply/1`, `apply_safe/1`): every `vct:///projects/<n>` link not already covered becomes the primary member of a workspace whose slug is the sanitized last segment of that point and whose name is the repository basename (fallbacks: link name, then point last segment). Coverage is by member point or normalized path, so a repository already in a workspace is never backfilled twice; an occupied slug is skipped; re-running is a no-op; and `apply_safe/1` rescues to a no-op plus one warning so boot never fails. A project linked while the node is running gets its single-member workspace at the NEXT boot.
- Materialization: a real directory holding one symlink per RESOLVED member in stored order, named by member id. `missing` and `nested` refs are skipped and their stale symlinks pruned; only symlinks are ever deleted. Workspaces are uncapped (the 100-project cap covers project links only). Members are host-local paths, and the VCT root repository stays context-only.

## 2. Lifecycle and API

Workspace management is a first-class core surface, mirrored by `EvoGit.AgentScheduler.RemoteAPI`, `EvoGit.RemoteNode`, the dashboard and the CLI.

- `EvoGit.VCT.create_workspace/2` (`name, members`), `/3` (`name, members, opts` OR `name, description, members` — a third argument that is a list is read as opts), and `/4` (`name, description, members, opts`). `members` is a non-empty ordered list of atom- or string-keyed `%{"point" => …}` / `%{"path" => …}` maps; the only opts key is `:slug` (plus `:description` in the compatibility clause). It returns `{:ok, entry}`.
- `rename_workspace/2`; `set_workspace_description/2` (a blank description normalizes to nil); `add_workspace_member/3` (opts `:position`, 0-based, clamped, nil appends); `remove_workspace_member/2` (accepts a member id, a ref map, a bare point or an absolute path; refuses `:last_member`); `reorder_workspace_members/2` (a list of member ids); `delete_workspace/1` (`:ok | {:error, :not_found}`).
- `workspace_entries/1` (batched roster, newest first, `:limit`); `workspace_entries/2` (one workspace; its opts list is accepted and IGNORED); `workspace_for_path/1` (a point or absolute path; exact-or-descendant member match, most specific path wins, ties newest; it does not accept a bare workspace name); `workspace_members/1`, `workspaces/1`, `workspaces_for/1`, and the process-free `workspace_point?/1`.
- Entry shape (flat, atom keys, no outer `:workspace`): `%{slug, name, description, point, path, members, missing, nested}`. `path` is the physical directory, and resolved member maps are `%{id, role, name, path, point}`. `missing` and `nested` carry normalized refs (derived id/role, canonical point, normalized path): `nested` is a ref that resolves to a workspace link, `missing` one that resolves to nothing.
- Error vocabulary: `:no_members, :invalid_slug, :invalid_name, :invalid_members, {:invalid_member, ref}, {:member_is_workspace, point}, :member_exists, :member_not_found, :last_member, :invalid_member_order, :not_found, :not_a_workspace, :invalid_point, :vct_unavailable`.
- There is no core find-or-create: `workspace_for_path/1` only finds, and the dashboard composes "link the repository, then create/find its workspace".
- `delete_workspace/1` removes the workspace row only (member links untouched). It additionally best-effort deletes the materialized directory's child symlinks, a regular `CONTEXT.md` and the then-empty directory from the working tree, uncommitted.
- CLI `mix vct.workspace`: `list | show | create | rename | add-member | remove-member | reorder | delete`. No verb sets a description after creation, and there is no `--json`.
- RPC/dashboard mirror: `EvoGit.AgentScheduler.RemoteAPI` exposes `workspaces/0`, `create_workspace/3,4`, `workspace_members/1`, `workspace_entries/0,1`, `workspaces_for/1`, `workspace_for_path/1`, `rename_workspace/2`, `set_workspace_description/2`, `add_workspace_member/3`, `remove_workspace_member/2`, `reorder_workspace_members/2` and `delete_workspace/1`. `EvoGit.RemoteNode` carries node-first twins (one extra leading node argument), and `EvoDash.NodeContext` is the dashboard mirror.
- Dashboard: the project list is workspaces only (one row per project, labelled by display `name`). Opening a repository path opens the workspace that owns it, or links the repository and creates a single-member workspace for it. The settings surface edits name/description and manages ordered members (add by absolute path or point, remove, reorder ↑/↓, remove disabled at one member), and a `missing`/`nested` ref renders as individually unavailable. Settings that are primary-scoped (genesis.toml status, project root, worktree init script, dev commands) use the primary member.

## 3. Execution — the agent starts at the workspace level

A task or interactive session admitted on a workspace point is a **workspace run**: the root agent sits one directory above every member repository and is responsible for all of them.

- Admission: `EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/2` → `admit_workspace_point/2` sets `:path` to the workspace physical directory plus `:workspace_point`, `:vct_point` and `:workspace` = `EvoGit.Core.Workspace.to_map/1` (STRING-keyed: `"point"`, `"slug"`, `"name"`, `"description"`, `"path"`, `"members"`, each member `"id"`, `"role"`, `"name"`, `"path"`, `"point"`). It forces `:persistent_state` false, drops `:starting_commit`, and carries `:workspace_bases` when a continuation supplied bases. `:workspace_members` is NOT an admission opt: it is a process-dictionary key installed at agent setup and consumed by the sandbox.
- Refusals: an unresolvable point, a workspace with zero resolved members or no usable path is `{:error, :vct_link_unresolvable}`; an interactive build is `{:error, {:invalid_session_opts, {:vct_link_unresolvable, point}}}`; a runtime call without `:workspace` is `{:error, :workspace_missing}`.
- Worktrees (`EvoGit.AgentScheduler.WorkspaceWorktrees`): one ordinary worktree per member at `<member_root>/.genesis/workers/worker_T<n>_A<m>`, on branch `evogit-agent-T<n>-A<m>` computed once per agent so the name is identical across that agent's members (a subagent gets its own names). `<n>` comes from `WorkspaceLifecycle.next_task_number/2` scanning the PRIMARY member's `.genesis/workers`. The base is a seeded `:workspace_bases` sha when it resolves in that member repository, else that member's HEAD, else `{:error, {:worktree_create_failed, …}}`. Real repository working trees are never written, and the shell tool also refuses a `cd` into the main copy combined with a mutating git command.
- Working directory (`EvoGit.Runtime.Workspace.View`): a private per-agent view directory at `<data_dir>/workspace_views/<task_id>/<agent_local_id>` — outside the VCT tree, not a git repository. It holds one directory symlink per reached member (named by member id) pointing at that agent's worktree, plus a symlink (copy fallback) to the workspace's own `CONTEXT.md` when it exists. It is reclaimed with `View.remove_task/2` after the report and on error.
- Scope: the root agent's cwd is its view directory and it is responsible for every member. A subagent whose `node_path` is `./<member-id>/…` reaches only that member (its context node loads against that member's worktree, member prefix stripped, and its phylo base is that worktree's HEAD); a subagent at `./` — or at any path whose first segment names no member — reaches every member and keeps the parent's view directory. A child's member set must be a subset of the parent's (`{:error, {:workspace_member_out_of_scope, msg}}`). Worktree count scales with agents × reached members, not with fan-out.
- Context (`EvoGit.Core.ContextNode.build_workspace_context/5`): the global stage, then the workspace's own `CONTEXT.md` read from the real workspace directory (the assigned node, Shared+Local, when `node_path` is `.`/`./`; otherwise an ancestor rendering Shared only), then each reached member's chain read from that member's WORKTREE with labels `<member-id>/CONTEXT.md` — never through the view symlink, never from the real repository. `node_path` is workspace-relative, and the split rule is `EvoGit.Core.Workspace.scope_for_node_path/2`.
- Prompt (`EvoGit.Agent.WorkspacePrompt.section/1`, prompt slot 2 — after the context tree, before repo notes, re-rendered on compression refresh): ONE `# Workspace` section with a facts block (`Name`, `VCT point`, `Physical path`, `Description` when non-blank), a table `id | role | repo path | cwd-relative path` (the cwd column is literally `./<id>`; an unresolved path renders `(unresolved)`), the clause "this workspace is not itself a git repository … run git per member and write only to member worktrees … the context tools write the WORKSPACE's own `CONTEXT.md`", a ROOT-or-NESTED authority bullet, and a delegation clause (a subagent's node path is workspace-relative; `./<member-id>/…` scopes it to that member, so a narrower path costs fewer worktrees). The section renders only when the state carries a non-empty `:workspace`.
- Write authority: `EvoGit.Agent.Tools.WorkspaceScope.check_scope/1` plus `Shared.validate_file_scope/4` resolve real paths (symlinks, depth cap 40), so a write is allowed only under this agent's own member worktrees; the view directory is not a write root. The context tools are confined to the workspace point by `:workspace_context_root` and are the only permitted writes in the read-only Assistant variant. A completed run commits `<workspace dir>/CONTEXT.md` in the VCT root repository through `EvoGit.Runtime.Workspace.ContextCommit.commit/3` (`vct: update context for <point>`), returning the 12-char HEAD or nil and never failing the task.
- Sandbox: `EvoGit.Sandbox.workspace_spec_opts/0` builds a workspace spec whose write roots are the agent's member worktree paths, and whose git metadata access covers EVERY member's metadata dirs plus the VCT root's (list form, first entry mirrored as `git_metadata_dir`). The workspace context root is passed as `workspace_write_paths` (rendered as the macOS genesis grant), and the shell cwd is the view directory, so it is a read-only cwd by construction. A backend without the 5-arity path falls back to plain `run/4`. On a host with no sandbox (`EvoGit.Sandbox.None`) enforcement is tool-policy only, and one explanatory line is logged per BEAM.
- Completion (`EvoGit.Runtime.Helpers.workspace_report/4`): the report carries `result`, `commit_sha`, `branch_name`, `tag`, `repos`, `vct` (plus `usage`/`agent_count` when present). `repos` is `%{member_id => %{commit_sha, branch_name, base_sha}}` for EVERY member in stored order: a changed member reports its committed sha, its base and the shared branch name, and the name is reported only when that ref points exactly at the committed sha (the branch already exists at the worktree base, so it is nil otherwise); an unchanged member keeps its entry with `commit_sha: base_sha, branch_name: nil`. Top-level `commit_sha`/`branch_name` mirror the primary member (nil when there is no primary), and `vct` is `%{point, commit_sha}`. Both maps are atom-keyed in memory and string-keyed once persisted (`repos`/`vct` are outside `Store.Codec`'s data fields).
- Review: the dashboard builds one card per member from the task's `:workspace` roster joined by member id with the result's `repos` map (`EvoDashWeb.WorkspaceFacts.repo_entries/1`), so a roster member missing from the result still gets a card and a result entry naming an unknown member is dropped. Merge/reject run per member path with that member's own merge targets, and "Merge all repositories" appears when at least two unresolved change-bearing members exist. A member with a nil `branch_name` shows "No code changes in this repository." and no merge action. Task-level actions (PR, extract skills, auto-resolve, review metadata) use the primary entry (`Aggregates.primary/1`: `member_role == "primary"`, else `repo_id == "primary"`, else the first).
- Pause/resume: `EvoGit.TaskRegistry.Pause` answers `{:error, :not_pausable}` for a workspace run and resume refuses it too; the dashboard additionally sets `can_resume: false`, so no follow-up task is offered.
- Interactive: an interactive task on a workspace point runs `EvoGit.Runtime.WorkspaceSession.run/2` — the same facts, worktrees, view directory and report, with session lifetime; `session_mode: "oneshot"` raises there. A project-scoped Assistant conversation is workspace-scoped read-only: built with `repo_less: true` plus the workspace facts and `:path` = the point, so it has no member worktrees, its cwd is the workspace physical directory, writes are blocked, and it renders the same `# Workspace` section without a context-tree chain; a workspace with zero resolved members refuses its first message. The general `/assistant` session is a plain repo-less `SelfReflective` session.
- Genesis: `admit_genesis_workspace_point/2` rewrites `:path` to the PRIMARY member's OS path and drops `:workspace`, `:workspace_point`, `:vct_point` and `:workspace_bases`, so the task row and execution are an ordinary repository task (pausable and resumable again). `:reflect` on a workspace point is refused with `{:error, :workspace_not_supported_for_reflect}`.
- `:virtual_node` exists nowhere in the core runtime. The dashboard keeps one legacy reader over a stored old task's opts (`EvoDashWeb.WorkspaceFacts.legacy_virtual_node?/1`), so a pre-workspace task is never offered pause/resume.

## 4. Retirement of `foreign_repos`

`foreign_repos` is REMOVED, not deprecated in parallel: the workspace member list is its only replacement.

| Surface | State |
|---|---|
| `%EvoGit.Core.ForeignRepo{}` | deleted; `EvoGit.Core.LinkedRoot` is built from workspace members only |
| `EvoGit.AgentScheduler.ForeignWorktree` | deleted; member worktrees are the one mechanism |
| task opt `:foreign_repos` | never admitted; absent from `RuntimeOpts`, dispatch/spec plumbing, archive writers and `@atomized_opt_keys`, and `EvoGit.TaskCommitGraph` never reads it |
| `genesis.toml` `foreign_repos` | `EvoGit.ProjectConfig.read/1` drops the key and logs ONE deprecation warning per config path, latched in `:persistent_term` (`reset_foreign_repos_warning/1` is the test seam); `foreign_repos/1` is not public API, and a malformed value never raises |
| prompts (`# Linked Projects`, writable-foreign clauses, per-role foreign paragraphs) | deleted; the `# Workspace` section and the authority bullet replace them, and tests assert the retired titles never render |
| dashboard foreign-repo editor/events/assigns/sessionStorage, review's foreign derivation, task-card foreign badges | deleted; only prose comments and the frozen archive column still name the word |
| `RemoteAPI`/`RemoteNode`/MCP surfaces naming foreign repos | workspace member mutations only |
| docs (`docs/vct-links.md` §8, this record) | the workspace model is the contract |

A stored task created by an older build may still carry `:foreign_repos` in its opts; such a task is inert — no surface renders extra repositories.

`EvoGit.Core.LinkedRoot` is RETAINED but members-only: `kind: :workspace_member`, `writable: false`, and `from_workspace_members/1` the sole funnel (dedupe by normalized absolute path, returning `{roots, missing_points}`). Nothing produces its consumers today — `Agent.State.linked_roots` and the `:linked_roots`/`:linked_missing`/`:vct_point` spec opts are forwarded end to end, but no prompt section or sandbox grant reads them — so it is vestigial plumbing rather than a live path.

## 5. Non-goals

- No change to where a member repository's own worktree lives, and no direct writes into a real repository's working tree.
- No nested workspaces; a workspace member is a repository, never another workspace.
- No per-member writability flag — every member is writable; read-only sharing is a plain repository the user never adds.
- No workspace-level git repository: the VCT root tracks contexts only.
- No pause/resume or durable agent-state checkpoints for workspace runs.
- No remote (`vct://<host>/…`) workspaces.

## 6. What is pinned

- Create, rename and member edits, including the one-primary rule across creation, an add at position 0, a reorder and a removal.
- Backfill idempotence: coverage by point or normalized path, an occupied slug skipped, and `apply_safe/1` never failing boot.
- One worktree per reached member plus the per-agent view directory and the per-member `repos` report.
- The `genesis.toml` warn-once latch and a malformed `foreign_repos` value not raising.
- No production reader of the retired `:foreign_repos` key, with old stored tasks rendering no extra repositories.
- A genesis task on a workspace point settling to the primary member's repository.

## 7. Open questions (recorded, not blocking)

1. Does a subagent need a writable worktree for a member another agent of the same task is editing, given each agent's worktree is isolated and the parent merges?
2. Should adding a member at position 0 make it primary, or should reorder move the primary role — today role and position are independent?
3. Unlinking a member's project link leaves the ref in the row reported `missing`: keep reporting it, drop it on unlink, or surface it for repair?
4. Should the vestigial `LinkedRoot` and its unconsumed forwarded opts be deleted?
5. A reorder submitted while a member is `missing` is refused `:invalid_member_order` because the dashboard never submits unresolved ids. Should the core accept a partial order, or should the dashboard reorder the stored ref instead?
