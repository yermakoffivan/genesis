# Workspace Model — a workspace groups one or more git repositories

Status: **implemented.**
This record defines the current model in which a workspace groups one or more projects (git repositories) behind one editable workspace name, executed as ONE agent scope.
A workspace point is a writable multi-repository run; no point is executed as a read-only virtual node.
`docs/virtual-tree.md` stays authoritative for the `vct:///` namespace, storage and materialization.
`docs/vct-links.md` §6 covers workspace execution and §8 accounts for the `foreign_repos` removal, whose contract is §4 of this record.
Read this before changing the workspace surface, task admission, the runtime phases, the sandbox spec, a role prompt, the review surface, or anything that reads `foreign_repos`.

## 1. The model

| Concept | Definition |
|---|---|
| workspace | the grouping unit: one `slug` (stable at creation, repairable via `change_workspace_slug/2`), one editable display `name`, optional `description`, and an ORDERED member list of at least one git repository |
| member (project) | a real git repository in a workspace; carries an `id`, one `role`, an optional `point` (`vct:///projects/<n>`), and an absolute `path` |
| primary member | the FIRST member in the ordered member list, stored with `role: "primary"`; the workspace's default repository for single-repository facts (top-level `commit_sha`/`branch_name`, PR/review actions, primary-scoped settings) |
| workspace point | `vct:///workspaces/<slug>` — the workspace's link point and the one task/session admission value (a `vct:///projects/<n>` link is the separate registration of one project/repository) |
| physical path | `<data_dir>/vct/workspaces/<slug>` — the workspace's directory inside the VCT root git repository (`<data_dir>/vct`), a real directory holding one symlink per RESOLVED member, named by member id |

- Primary is POSITIONAL: the FIRST member of the ordered list is always the `role: "primary"` one, and every other member is `"member"`. Creation makes index 0 primary, `add_workspace_member/3` promotes a member inserted at `position: 0` and demotes the previous primary, and `reorder_workspace_members/2` reassigns roles by position, so moving a repository to the front makes it primary. A removal promotes the first survivor (`ensure_primary/1`), so the one-primary invariant always holds. The stored role is a materialized copy of that position, and task-level single-repository actions use the primary member, which is always the first one.
- Member `id`: a stored id is kept verbatim on read. Otherwise the id is derived from the member link's OS-path basename, else the ref's path basename, else the point's last segment, sanitized (`/`, `\` → `-`, control characters stripped, blank/`.`/`..` → `"member"`) and deduped `-2`, `-3` … in stored order within ONE workspace. Ids may repeat across workspaces, and materialization uses the first occurrence. A caller-supplied `"id"` or `"role"` in a create ref is ignored.
- `name` defaults INSIDE `create_workspace` when it is blank or nil: the first member's resolved repository basename, else the ref's path basename, else the point's last segment, else `{:error, :invalid_name}`. Renaming changes `name` only — never the point, the storage keys or the drafts.
- `slug`: `opts[:slug]` when given (it must be a valid path segment, else `{:error, :invalid_slug}`), else `Table.point_segment(display_name)` — a sanitizer, not a slugifier (`/`, `\` → `-`, control characters stripped, trimmed, `""`/`"."`/`".."` → `"project"`, no downcasing).
- Member `point`: any parseable `vct:///…` point that is not a workspace point (a workspace point is refused as `{:member_is_workspace, point}`). At least one of point/path must be present, and a blank or relative path is `{:invalid_member, ref}`.
- Create is a SLUG-KEYED idempotent upsert: an identical payload is a no-op, a different payload replaces the row in place at the same list position while keeping `last_opened_at`, and a new slug appends. Re-running creation is safe.
- Backfill of pre-existing project links runs ONLY from `EvoGit.VCT.init/1` (`EvoGit.VCT.Backfill.plan/1`, `apply/1`, `apply_safe/1`), and `plan/1` is PURE and process-free.
- It derives BOTH the slug and the display name from ONE identity — the linked repository's directory basename, else the link's normalized display name, else the project point's last segment — so `vct:///projects/foobar` bound to `/home/bill/Source/genesis` becomes `vct:///workspaces/genesis` NAMED `genesis`.
- The slug is that identity through `EvoGit.VCT.Table.point_segment/1` and the name is the identity verbatim, so the two can never disagree.
- Every uncovered `vct:///projects/<n>` link becomes the primary member of a single-member workspace carrying the SOURCE link's `last_opened_at` (`nil` stays nil) and no description.
- A slug already occupied — by an existing workspace point, or by a spec planned earlier in the same pass — is DEDUPED `<slug>-2`, `<slug>-3`, …, never skipped, and coverage is by member point or normalized OS path (through the stored ref or the link it resolves to), so every uncovered project link gets a workspace exactly once.
- Re-running is a strict no-op, and `apply_safe/1` rescues to a no-op plus one warning so boot never fails; a project linked while the node runs gets its workspace at the NEXT boot.
- Raw store rows the decoder cannot understand are PRESERVED verbatim and written back on every persist (`EvoGit.VCT.Links.persist/3`), never deleted; a decoded link always wins a point it now owns.
- Materialization: a real directory holding one symlink per RESOLVED member in stored order, named by member id. `missing` and `nested` refs are skipped and their stale symlinks pruned; only symlinks are ever deleted. Workspaces are uncapped (the 100-project cap covers project links only). Members are host-local paths, and the VCT root repository's TRACKED content is contexts only: `projects/`, `genesis-source` and every member symlink are gitignored, while each workspace's own `CONTEXT.md` is the one re-included file, and `.genesis/` is appended to that repository's `.gitignore` by the workspace-worktree path so the worktree machinery is never committed content. That same repository is also the one whose worktrees host workspace runs (§3).

## 2. Lifecycle and API

Workspace management is a first-class core surface, mirrored by `EvoGit.AgentScheduler.RemoteAPI`, `EvoGit.RemoteNode`, the dashboard and the CLI.

- `EvoGit.VCT.create_workspace/2` (`name, members`), `/3` (`name, members, opts` OR `name, description, members` — a third argument that is a list is read as opts), and `/4` (`name, description, members, opts`). `members` is a non-empty ordered list of atom- or string-keyed `%{"point" => …}` / `%{"path" => …}` maps; the only opts key is `:slug` (plus `:description` in the compatibility clause). It returns `{:ok, entry}`.
- `rename_workspace/2`; `set_workspace_description/2` (a blank description normalizes to nil); `add_workspace_member/3` (opts `:position`, 0-based, clamped, nil appends; a ref that RESOLVES to an existing member — the same point, the same normalized absolute path, or a point resolving to that member's path — is `{:error, :member_exists}`, identity rather than point+path equality); `remove_workspace_member/2` (accepts a member id, a ref map, a bare point or an absolute path; refuses `:last_member`); `reorder_workspace_members/2` (a list of member ids); `delete_workspace/1` (`:ok | {:error, :not_found}`).
- `change_workspace_slug/2` (`key, new_slug`) replaces ONLY a workspace's point; §Slug repair below pins the rules.
- `workspace_entries/1` (batched roster, newest first, `:limit`); `workspace_entries/2` (one workspace; its opts list is accepted and IGNORED); `workspace_for_path/1` (a point or absolute path; exact-or-descendant member match, most specific path wins, ties newest; it does not accept a bare workspace name); `workspace_members/1`, `workspaces/1`, `workspaces_for/1`, and the process-free `workspace_point?/1`.
- Entry shape (flat, atom keys, no outer `:workspace`): `%{slug, name, description, point, path, members, missing, nested}`. `path` is the physical directory, and resolved member maps are `%{id, role, name, path, point}`. `missing` and `nested` carry normalized refs (derived id/role, canonical point, normalized path): `nested` is a ref that resolves to a workspace link, `missing` one that resolves to nothing.
- Error vocabulary: `:no_members, :invalid_slug, :invalid_name, :invalid_members, {:invalid_member, ref}, {:member_is_workspace, point}, :member_exists, :member_not_found, :last_member, :invalid_member_order, :not_found, :not_a_workspace, :invalid_point, :reserved_point, :slug_taken, :vct_unavailable`.
- There is no core find-or-create: `workspace_for_path/1` only finds, and the dashboard composes "link the repository, then create/find its workspace".
- `delete_workspace/1` removes the workspace row only (member links untouched). It additionally best-effort deletes the materialized directory's child symlinks, a regular `CONTEXT.md` and the then-empty directory from the working tree, uncommitted.
- CLI `mix vct.workspace`: `list | show | create | rename | set-slug | add-member | remove-member | reorder | delete`. No verb sets a description after creation, and there is no `--json`.
- RPC/dashboard mirror: `EvoGit.AgentScheduler.RemoteAPI` exposes `workspaces/0`, `create_workspace/3,4`, `workspace_members/1`, `workspace_entries/0,1`, `workspaces_for/1`, `workspace_for_path/1`, `rename_workspace/2`, `set_workspace_description/2`, `add_workspace_member/3`, `remove_workspace_member/2`, `reorder_workspace_members/2` and `delete_workspace/1`. `EvoGit.RemoteNode` carries node-first twins (one extra leading node argument), and `EvoDash.NodeContext` is the dashboard mirror.
- Dashboard: the project list is workspaces only (one row per workspace, labelled by its display `name`). Opening a repository path opens the workspace that owns it, or links the repository and creates a single-member workspace for it. The settings surface edits name/description and manages ordered members (add by absolute path or point, remove, reorder ↑/↓, remove disabled at one member), and a `missing`/`nested` ref renders as individually unavailable. Settings that are primary-scoped (genesis.toml status, project root, worktree init script, dev commands) use the primary member.

### Task → workspace linkage

- Migration `20260815000013_task_workspace_linkage.exs` adds `tasks.linked_workspace_point` (TEXT NULL; a canonical workspace point or NULL), and the column is purely ANNOTATIVE: it is NOT a `%EvoGit.TaskInfo{}` field, NOT in `EvoGit.Store.Codec.task_columns/0`, never round-tripped by `put_task/2`, and it changes NO execution semantics.
- `:workspace` in the JSON `opts` stays the ONE execution-mode switch, and `project_path`, `opts` and `updated_at` are never written.
- `EvoGit.VCT.TaskLinkage` plans `{stored_os_path, workspace_point}` pairs PURELY (`link_all/2`): the UNION of a member pass (every workspace member's stored path, or its resolved point's path) and a project pass (every project link whose normalized OS path is a member path, contributing its stored path spelling), deduped by the exact SQL value so the first workspace wins.
- Exactly ONE `EvoGit.Store.link_tasks_to_workspaces/2` call writes them, updating only rows whose `linked_workspace_point IS NULL` and that are not already workspace-scoped (`$.workspace_point`, or a `$.vct_point` under `vct:///workspaces/…`); it is idempotent and makes no call when no pair exists.
- The linkage runs from `EvoGit.VCT.init/1` at boot ONLY, and `link_all_safe/2` never fails boot.
- `EvoGit.Store.relink_workspace_point/2` rewrites the column plus the `$.vct_point`, `$.workspace_point` and `$.workspace.point` JSON keys.

### Slug repair

- `EvoGit.VCT.change_workspace_slug/2` (`EvoGit.VCT.SlugRepair.change_slug/3` + `handle_change/3`; CLI `mix vct.workspace set-slug <name-or-point> <new-slug>`) is the ONE repair path for a slug, including one minted by backfill.
- It resolves the key (a workspace point, a bare workspace name, or a `%EvoGit.VCT.Path{}`), validates the new slug STRICTER than creation does, and replaces ONLY the point: `name`, `description`, member ids, order, the positional `"primary"` role and `last_opened_at` are preserved byte-for-byte, and the name is never re-derived from the new slug.
  Creation accepts any valid path segment (`EvoGit.VCT.Path.valid_segment?/1`), while `EvoGit.VCT.SlugRepair.valid_slug?/1` additionally requires the sanitizer to be a fixed point (`Table.point_segment(slug) == slug`) and refuses any whitespace, so a slug the sanitizer would rewrite is `{:error, :invalid_slug}` here.
- It persists the ROW FIRST through the one mutation funnel `EvoGit.VCT.Links.commit/4` (persist → exactly ONE `{:vct_updated, node()}` broadcast → materialization ops: remove the old `<vct_dir>/workspaces/<old_slug>` directory, materialize the new one), and ONLY after a successful commit rewrites tasks through `EvoGit.Store.relink_workspace_point/2`.
- That task rewrite is BEST EFFORT: a failure logs one warning and never fails the reply.
- A request naming the current slug is a total no-op — no persist, no broadcast, no materialization, no `last_opened_at` churn.

## 3. Execution — the agent starts at the workspace level

A task or interactive session admitted on a workspace point is a **workspace run**: the root agent runs in its own git worktree of the VCT root repository, whose `workspaces/<slug>` directory is its cwd and holds one member symlink per reached member, and it is responsible for all of them.

- Admission: `EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/2` (whose second argument is the optional task type and defaults to `nil`) → `admit_workspace_point/2` sets `:path` to the workspace's resolved own path (through `EvoGit.AgentScheduler.WorkspaceDispatch.repo_root/2`) plus `:workspace_point`, `:vct_point` and `:workspace` = `EvoGit.Core.Workspace.to_map/1` (STRING-keyed, each member carrying `"id"`, `"role"`, `"name"`, `"path"`, `"point"`).
  It forces `:persistent_state` false and carries `:workspace_bases` when a continuation supplied bases; admission never touches `:starting_commit` — the runtime-opts build (`build_runtime_opts/2`) omits it for any workspace run, because each member is based on its own seeded or HEAD commit; `:workspace_members` is NOT an admission opt but a process-dictionary key installed at agent setup and consumed by the sandbox.
  The SESSION then installs the actual worktrees and cwd, so the admitted `:path` is only the planned location; `%EvoGit.AgentScheduler.SchedMeta{}` keeps the field name `workspace_view`, which holds that PLANNED `<vct_root>/.genesis/workers/<worker>/workspaces/<slug>` directory.
- Refusals: an unresolvable point, a workspace with zero resolved members or no usable path is `{:error, :vct_link_unresolvable}`; an interactive build is `{:error, {:invalid_session_opts, {:vct_link_unresolvable, point}}}`; a runtime call without `:workspace` is `{:error, :workspace_missing}`.
- Member worktrees (`EvoGit.AgentScheduler.WorkspaceWorktrees`): one ordinary worktree per member at `<member_root>/.genesis/workers/worker_T<n>_A<m>`, on branch `evogit-agent-T<n>-A<m>` computed once per agent so the name is identical across that agent's members (a subagent gets its own names). `<n>` comes from `WorkspaceLifecycle.next_task_number/2` scanning the PRIMARY member's `.genesis/workers`. The base is a seeded `:workspace_bases` sha when it resolves in that member repository, else that member's HEAD, else `{:error, {:worktree_create_failed, …}}`. Real repository working trees are never written, and the shell tool also refuses a `cd` into the main copy combined with a mutating git command.
- VCT-root worktree (`EvoGit.AgentScheduler.WorkspaceWorktree.path/3`, `ensure/5`): the agent additionally gets a REAL git worktree of the VCT root repository at `<vct_root>/.genesis/workers/worker_T<n>_A<m>`, created through the ORDINARY single-repo create pipeline (`EvoGit.AgentScheduler.Worktrees.prepare_new_worktree/5`) with a `repo_id: "vct"` spec on that agent's task-scoped branch name.
  `ensure/5` first ensures `.genesis/` is a line in the VCT root `.gitignore` (every existing line preserved byte-for-byte), ensures the VCT repository has a commit (creating ONE empty initial commit `vct: initialize workspace tree` when it has none), and ensures the workers directory; an existing worktree is REUSED untouched.
- Workspace directory (`WorkspaceWorktree.workspace_dir/2`): the agent's cwd is `<worktree>/workspaces/<slug>`, holding one DIRECTORY SYMLINK per reached member (named by member id, pointing at that member's own worktree) plus the workspace's own `CONTEXT.md` as a regular file tracked by the VCT repository and committed on that agent's branch.
- Install order (`EvoGit.Agent.Session.WorkspaceInstall.install/5`): the member worktrees are created (`WorkspaceWorktrees.ensure_all/5`) and registered with the `WorktreeManager` (`keep_on_exit: true` — they are the deliverable) BEFORE anything can raise; then the VCT worktree is created (`WorkspaceWorktree.ensure/5`) and registered SEPARATELY with a NIL branch so an abnormal exit reclaims it; then the process-dictionary facts are installed, including `vct_facts_from_workspace_dir/1`'s `%{worktree: _, vct_root: _}` derived from a cwd of the exact shape `<vct_root>/.genesis/workers/worker_*/workspaces/<slug>` (else `nil`).
- Reclamation: a normal end removes the VCT worktree in `EvoGit.Agent.Session.terminate/3` through `WorkspaceWorktree.destroy/2`, which only removes a STRICT descendant of `<vct_root>/.genesis/workers` and NEVER the branch (the branch carries the workspace `CONTEXT.md` commits and is part of the deliverable); crash/kill/shutdown reclamation rides the `WorktreeManager` registration, and `WorkspaceWorktree.framework_root?/2` refuses to tear down the VCT root, an ancestor of it, or a non-worker path under `<vct_root>/.genesis`.
- Scope: the root agent's cwd is its workspace directory inside its VCT worktree and it is responsible for every member. A subagent whose `node_path` is `./<member-id>/…` reaches only that member (its context node loads against that member's worktree, member prefix stripped, and its phylo base is that worktree's HEAD); a subagent at `./` — or at any path whose first segment names no member — reaches every member and keeps the parent's workspace directory. A child's member set must be a subset of the parent's (`{:error, {:workspace_member_out_of_scope, msg}}`). Worktree count scales with agents × reached members, not with fan-out.
- Context (`EvoGit.Core.ContextNode.build_workspace_context/5`): the global stage, then the workspace's own `CONTEXT.md` read from the AGENT's workspace directory (`<vct_worktree>/workspaces/<slug>`; the assigned node, Shared+Local, when `node_path` is `.`/`./`, otherwise an ancestor rendering Shared only), falling back to the workspace's physical directory for the READ-ONLY repo-less session, then each reached member's chain read from that member's WORKTREE with labels `<member-id>/CONTEXT.md` — never from the real repository and never through the member symlink. `node_path` is workspace-relative, and the split rule is `EvoGit.Core.Workspace.scope_for_node_path/2`.
- Prompt (`EvoGit.Agent.WorkspacePrompt.section/1` + `EvoGit.Agents.PromptFragments`, prompt slot 2 — after the context tree, before repo notes, re-rendered on compression refresh): ONE `# Workspace` section with a facts block (`Name`, `VCT point`, `Physical path`, `Description` when non-blank) and a table `id | role | repo path | cwd-relative path` (the cwd column is literally `./<id>`; an unresolved path renders `(unresolved)`).
  The writable clause teaches that the workspace is not itself a member repository yet the cwd IS a git worktree of the VCT root repository: `./CONTEXT.md` is the workspace's own context, a regular file tracked by that repository, so its edits land on the agent's branch and the run commits them, while `./<member-id>` are directory symlinks into the agent's own member worktrees, so git runs per member (`git -C <member-id>/...`) and every write goes to a member worktree, never a real repository's working tree.
  The context tools write the WORKSPACE's own `CONTEXT.md`, not a member's, and the ROOT/NESTED authority bullet and the delegation clause are unchanged; the section renders only when the state carries a non-empty `:workspace`.
  The READ-ONLY repo-less Assistant variant uses `workspace_read_only_clause/0` instead: the same member symlinks for reads, no code writes, only the workspace `CONTEXT.md` writable, and no worktree prose.
- Write authority: `EvoGit.Agent.Tools.WorkspaceScope.check_scope/1` plus `Shared.validate_file_scope/4` resolve real paths (symlinks, depth cap 40), so a generic write is allowed only under this agent's own member worktrees; the workspace directory is NOT a general write root.
  The context tools write `./CONTEXT.md` in the agent's OWN workspace directory, whose process-dictionary `:workspace_context_root` is installed at agent setup (its physical-path fallback exists only for the READ-ONLY repo-less Assistant shape), and at completion `EvoGit.AgentScheduler.WorkspaceDispatch.commit_pending_context/0` commits that file on the agent's VCT branch (message `workspace: update context for <point>`); a failure is logged and never fails the task.
- Sandbox: the sandbox dispatch's internal workspace grant (`workspace_spec_opts/0` in `EvoGit.Sandbox`, fed by the process-dictionary `:workspace_members` list) grants `write_roots` = every member worktree path plus the agent's workspace directory, `git_metadata_dir` = every member's git metadata dirs plus the VCT root's (a LIST that lands in the spec's `git_metadata_dirs`, whose first entry is mirrored as `git_metadata_dir`), and `workspace_write_paths` = the agent's workspace directory, which macOS renders as its genesis-scoped write grant instead of the config/data dirs.
  The shell cwd is the agent's workspace directory, so member content is reachable only through the member symlinks and every write lands in a member worktree; a backend without the 5-arity path falls back to plain `run/4`, and `EvoGit.Sandbox.None` enforces nothing at the OS layer and says so once per BEAM.
- Completion (`EvoGit.Runtime.Helpers.workspace_report/4`): the report carries `result`, `commit_sha`, `branch_name`, `tag`, `repos`, `vct` (plus `usage`/`agent_count` when present).
  `repos` is `%{member_id => %{commit_sha, branch_name, base_sha}}` for EVERY member in stored order: a changed member reports its committed sha, its base and the shared branch name (nil unless that ref points exactly at the committed sha), and an unchanged member keeps `commit_sha: base_sha, branch_name: nil`.
  Top-level `commit_sha`/`branch_name` mirror the primary member (nil when there is no primary), and `vct` is `%{point, commit_sha, branch_name}` — the workspace point, the workspace-context commit's 12-char sha (nil when nothing changed or git failed) and the agent's VCT branch.
  Both maps are atom-keyed in memory and string-keyed once persisted (`repos`/`vct` are outside `Store.Codec`'s data fields).
- Review: the dashboard builds one card per member from the task's `:workspace` roster joined by member id with the result's `repos` map (`EvoDashWeb.WorkspaceFacts.repo_entries/1`), so a roster member missing from the result still gets a card and a result entry naming an unknown member is dropped. Merge/reject run per member path with that member's own merge targets, and "Merge all repositories" appears when at least two unresolved change-bearing members exist. A member with a nil `branch_name` shows "No code changes in this repository." and no merge action. Task-level actions (PR, extract skills, auto-resolve, review metadata) use the primary entry (`Aggregates.primary/1`: `member_role == "primary"`, else `repo_id == "primary"`, else the first).
- Pause/resume: `EvoGit.TaskRegistry.Pause` answers `{:error, :not_pausable}` for a workspace run and resume refuses it too; the dashboard additionally sets `can_resume: false`, so no follow-up task is offered.
- Interactive: an interactive task on a workspace point runs `EvoGit.Runtime.WorkspaceSession.run/2` — the same facts, member worktrees, workspace directory and report, with session lifetime; `session_mode: "oneshot"` raises there.
  An Assistant conversation scoped to a workspace point is read-only over that workspace: built with `repo_less: true` plus the workspace facts and `:path` = the point, so it provisions no worktree, its cwd is the workspace's physical directory in the VCT root repository's working tree, writes are blocked except the workspace `CONTEXT.md`, and it renders the same `# Workspace` section without a context-tree chain; a workspace with zero resolved members refuses its first message.
  The general `/assistant` session is a plain repo-less `SelfReflective` session.
- Genesis: `admit_genesis_workspace_point/2` rewrites `:path` to the PRIMARY member's OS path and drops `:workspace`, `:workspace_point`, `:vct_point` and `:workspace_bases`, so the task row and execution are an ordinary repository task (pausable and resumable again). `:reflect` on a workspace point is refused with `{:error, :workspace_not_supported_for_reflect}`.
- `:virtual_node` exists nowhere in the core runtime. The dashboard keeps one legacy reader over a stored old task's opts (`EvoDashWeb.WorkspaceFacts.legacy_virtual_node?/1`), so a pre-workspace task is never offered pause/resume.

## 4. Retirement of `foreign_repos`

`foreign_repos` is REMOVED, not deprecated in parallel: the workspace member list is its only replacement.

| Surface | State |
|---|---|
| `%EvoGit.Core.ForeignRepo{}` | deleted |
| `EvoGit.Core.LinkedRoot` | deleted; the workspace member list is the sole multi-root representation |
| `EvoGit.AgentScheduler.ForeignWorktree` | deleted; member worktrees are the one mechanism |
| task opt `:foreign_repos` | never admitted; absent from `RuntimeOpts`, dispatch/spec plumbing, archive writers and `@atomized_opt_keys`, and `EvoGit.TaskCommitGraph` never reads it |
| `genesis.toml` `foreign_repos` | `EvoGit.ProjectConfig.read/1` drops the key and logs ONE deprecation warning per config path, latched in `:persistent_term` (`reset_foreign_repos_warning/1` is the test seam); `foreign_repos/1` is not public API, and a malformed value never raises |
| prompts (`# Linked Projects`, writable-foreign clauses, per-role foreign paragraphs) | deleted; the `# Workspace` section and the authority bullet replace them, and tests assert the retired titles never render |
| dashboard foreign-repo editor/events/assigns/sessionStorage, review's foreign derivation, task-card foreign badges | deleted; only prose comments and the frozen archive column still name the word |
| `RemoteAPI`/`RemoteNode`/MCP surfaces naming foreign repos | workspace member mutations only |
| docs (`docs/vct-links.md` §8, this record) | the workspace model is the contract |

A stored task created by an older build may still carry `:foreign_repos` in its opts; such a task is inert — no surface renders extra repositories.

`EvoGit.Core.LinkedRoot` is DELETED: the workspace member list is the only multi-root representation and the sole source of extra roots. What remains in agent state and the spec opts is plain resolved maps (no struct); nothing renders them, because the only extra-root prompt section a run has is a workspace run's `# Workspace`.

## 5. Non-goals

- No change to where a member repository's own worktree lives, and no direct writes into a real repository's working tree.
- No nested workspaces; a workspace member is a repository, never another workspace.
- No per-member writability flag — every member is writable; read-only sharing is a plain repository the user never adds.
- No member code in the VCT root repository: the VCT root never holds member code and its tracked content is contexts only, but it IS a git repository and a workspace agent runs in a worktree of it.
- No synthetic non-git workspace directory and no per-agent view directory: a workspace run's cwd is always a real directory inside a git worktree of the VCT root repository.
- No pause/resume or durable agent-state checkpoints for workspace runs.
- No workspace-level PR/merge object: single-repository actions stay primary-scoped.
- No per-run cleanup of the VCT branch — the branch is the deliverable.
- No remote (`vct://<host>/…`) workspaces.

## 6. What is pinned

- Create, rename and member edits, including the positional one-primary rule across creation, an add at position 0, a reorder and a removal.
- Slug repair: the row persists first (one broadcast, old directory removed, new one materialized), tasks are repointed only after a successful commit, and name/description/member ids/order/roles/`last_opened_at` survive byte-for-byte.
- Backfill identity, dedupe, `last_opened_at` preservation, coverage and the `apply_safe/1` never-fails-boot guarantee.
- Malformed link rows the decoder cannot read surviving every persist.
- The VCT worktree lifecycle: created per agent, reused when present, destroyed only under `<vct_root>/.genesis/workers`, branch never deleted.
- The cwd shape: one member symlink per reached member plus a tracked `./CONTEXT.md`.
- One worktree per reached member plus the per-member `repos` report and the `vct` report map with `branch_name`.
- Linkage idempotence and preservation: no `opts`/`project_path`/`updated_at` write, no `put_task/2` round-trip, and a second boot filling nothing new.
- The `genesis.toml` warn-once latch and a malformed `foreign_repos` value not raising.
- No production reader of the retired `:foreign_repos` key, with old stored tasks rendering no extra repositories.
- A genesis task on a workspace point settling to the primary member's repository.

## 7. Open questions (recorded, not blocking)

1. Unlinking a member's project link leaves the ref in the row reported `missing`: keep reporting it, drop it on unlink, or surface it for repair?
2. A reorder submitted while a member is `missing` is refused `:invalid_member_order` because the dashboard never submits unresolved ids. Should the core accept a partial order, or should the dashboard reorder the stored ref instead?
3. Linkage runs at boot only, so a task started on a plain OS path while the node runs is annotated only at the next boot — should linkage also be refreshed at task start?
4. A workspace run's VCT branch is never deleted: should it be reclaimed after review/merge?
