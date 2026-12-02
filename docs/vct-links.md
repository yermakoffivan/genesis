# VCT Links — the materialized link tree, workspace execution, and the removed foreign-repository input

Status: **implemented** — a link point is materialized inside `<data_dir>/vct/`, and a workspace point is executable as a workspace run that works in a git worktree of that root.
This is the authoritative record for the link vocabulary, the physical-path rule, the root repository, the materialization contract, workspace execution and the prompt-teaching contract, and it carries its own account of the `foreign_repos` removal in §8 — while `docs/workspace-model.md` §4 is the removal's contract.
`docs/workspace-model.md` is authoritative for what a workspace IS; `docs/virtual-tree.md` remains the base record for the namespace, the URL format, storage and migration history and is taken as given here (§3, §4).
Read all three before changing `EvoGit.VCT`, task admission, the sandbox spec, a role prompt, or anything that touches a workspace run.

## 1. Intent and non-goals

Intent: make a `vct:///…` point a location a process can actually `cd` into, not only a name in a table.

Three consequences drive the design:

1. **The tree becomes inspectable.** Opening `<data_dir>/vct/` shows the same structure the URLs describe, so an operator or an agent can look at the tree instead of querying the API.
2. **A workspace becomes runnable.** A task can start on a workspace point and work across every member repository, which is what makes a workspace a real unit of execution rather than a description.
3. **The retired foreign-repository input is gone.** It was a second spelling of the same idea — extra repositories handed to one agent — so its removal was a deletion rather than a redesign (§8).

Non-goals:

- **No filesystem feature beyond ordinary symlinks.** No FUSE, no overlay, no namespaces.
- **The VCT root holds no member code.** It IS a git repository, and a workspace run executes in a worktree of it, but its TRACKED content is contexts only: member symlinks are ignored, each workspace `CONTEXT.md` is re-included, and `.genesis/` is ignored (§4, §6).
- **No write reaches a real repository's working tree.** Writes go to member worktrees, and a project's own task writes in its own repository (§6.4).
- **No bytes move.** The tree copies and mirrors nothing, so it is not a backup or a portability mechanism for content.
- **No remote links.** `vct://<host>/…` stays rejected.

## 2. Vocabulary — link

Management vocabulary is **link**, as a noun and as a verb.

| Term | Meaning |
|---|---|
| link (verb) | register a point and bind it to a physical path inside the VCT root |
| linked project | a project that has a link point and a symlink at its physical path |
| unlink | remove a link point (`EvoGit.VCT.forget/1`) |
| link point | the canonical `vct:///…` address; the point IS the relative path inside the VCT root (§3) |
| link target | the absolute OS path a point binds to; what its symlink points at |
| physical path | `<data_dir>/vct/` joined with the point's segments; where the tree materializes the point |
| virtual node | **retired term**: a workspace point is executable but owns no repository of its own; the workspace LEVEL is the VCT root repository, and a workspace run executes in a worktree of it (§6) |
| workspace directory | `<worktree>/workspaces/<slug>` inside one agent's worktree of the VCT root: that agent's cwd, holding the workspace's own `CONTEXT.md` and one directory symlink per reached member (§6.2) |
| materialize | create a point's physical path: a symlink, or a real directory for a workspace |
| metadata-only | the degraded state where the table holds a point but nothing was materialized on disk (§5) |

The retired filesystem word survives in exactly two places: the architecture paragraph below, and the rename table in §9, which necessarily names the old symbols being replaced.
New prose, new identifiers and new UI copy say link; a review should reject a new occurrence of the retired word anywhere else.

**Why the VFS analogy.** The design borrows the idea of a mount from a filesystem/VFS: one tree walked by path, where some entries are links to storage that lives elsewhere and the tree itself holds almost no bytes.
Nothing else from a filesystem implementation is borrowed — no kernel driver, no bind mounts, no FUSE, no namespaces, no per-link overlay — because the VCT root is an ordinary directory containing ordinary symlinks.

## 3. The physical-path rule

```
physical_path(point) = <data_dir>/vct/<segments of point>
```

- The canonical `vct:///` path **is** the relative path inside `<data_dir>/vct/`; nothing else is stored and nothing is derived from the link target.
- `<data_dir>` is `EvoGit.Platform.data_dir/0`, so a `[data] dir` override relocates the tree coherently with the task store and the logs.
- Joining can never escape the root: every segment is already validated by `EvoGit.VCT.Path.parse/1` (no empty, `.`, `..`, `/` or control-character segment), and a point that fails to parse has no physical path at all.
- Only **points** are materialized, never their descendants. A path below a link point resolves through the link, which is exactly what lets `vct:///projects/genesis/apps/evo_git` name a real directory without a second entry.
- The point's `kind` decides the on-disk form: a project point and a reserved system point are a **symlink**; a workspace point is a **real directory** holding one symlink per resolved member, named by the member `id`.

Worked example with `<data_dir> = ~/.local/share/genesis`, project `genesis` at `/home/me/Source/genesis` and project `docs` at `/home/me/Source/genesis-doc`:

| Point | Physical path | On disk |
|---|---|---|
| `vct:///` | `~/.local/share/genesis/vct` | real directory, the VCT git repository |
| `vct:///projects/genesis` | `…/vct/projects/genesis` | symlink → `/home/me/Source/genesis` |
| `vct:///projects/genesis/apps/evo_git` | `…/vct/projects/genesis/apps/evo_git` | not created; reads resolve through the symlink |
| `vct:///projects/docs` | `…/vct/projects/docs` | symlink → `/home/me/Source/genesis-doc` |
| `vct:///workspaces/foobar` | `…/vct/workspaces/foobar` | real directory created by materialization; its own `CONTEXT.md` is tracked once a context write lands |
| `vct:///workspaces/foobar/genesis` | `…/vct/workspaces/foobar/genesis` | symlink named by the member `id` `genesis` → `/home/me/Source/genesis` |
| `vct:///workspaces/foobar/docs` | `…/vct/workspaces/foobar/docs` | symlink named by the member `id` `docs` → `/home/me/Source/genesis-doc` |
| `vct:///genesis-source` | `…/vct/genesis-source` | symlink → the source checkout (`EvoGit.SelfReflectiveSource.source_dir/0`) |

- A workspace member's symlink name is the member's stable `id` — its repository directory name, suffixed `-2`, `-3` … on collision inside one workspace.
- A member that does not resolve gets no symlink and keeps its `:missing` report; a member removed from the workspace loses its symlink on the next materialization.

## 4. The root repository

`<data_dir>/vct/` is **always** a git repository, created at boot (idempotent — an existing `.git` is reused, never re-initialized).
It is empty except for the context files, the materialized entries and the ignored `.genesis/` worktree machinery.

Boot order: the VCT child starts after `EvoGit.Store` (its link table lives there) and before `EvoGit.TaskRegistry`; at start it ensures the root repository, ensures the boot `.gitignore` (created when absent, otherwise extended with only the MISSING entries while every existing line is preserved), and reconciles materialization for the whole table (§5).

The repository is CONTEXT-ONLY and portable:

| Path in the tree | Committed | Why |
|---|---|---|
| `CONTEXT.md` (the root) | yes | the global context level |
| `workspaces/<slug>/CONTEXT.md` | yes | the workspace's own context |
| any other `CONTEXT.md` at a real path | yes | context is the VCT's only content |
| `projects/<name>` (symlink) | never | a machine-local target, ignored by `projects/` |
| `genesis-source` (symlink) | never | the same reason |
| `workspaces/<slug>/<member-id>` (symlink) | never | the same reason |
| `.genesis/` | never | agent worktrees of this repository are machinery, not content |
| anything reached through a symlink | never | a linked project is committed in its OWN repository |

The `.gitignore` entries ensured at boot by `EvoGit.VCT.Root.ensure_gitignore/1` — the file is created when absent, and an existing file is extended with only the missing entries, every existing line preserved — comment line first:

```
# link targets are machine-local; only CONTEXT.md files are tracked
projects/
genesis-source
workspaces/*/*
!workspaces/*/CONTEXT.md
*.tmp
*.tmp.*
```

- The negation is what keeps a workspace's own `CONTEXT.md` tracked while its member symlinks are ignored, so the only committable content of a workspace directory is `<workspace dir>/CONTEXT.md`.
- `.genesis/` is appended lazily rather than at boot: the workspace-worktree path (`EvoGit.AgentScheduler.WorkspaceWorktree`) adds it as its own trimmed line while preserving every existing line byte-for-byte, so the worktree machinery is never tracked content.
- `.gitignore` never learns a machine-local path: the same ignore file is correct on every host.
- Commits come from the global-context writer (`EvoGit.VCT.GlobalContext`) and from `EvoGit.AgentScheduler.WorkspaceDispatch.commit_pending_context/0` at completion (§6.4). Materialization itself never stages or commits.
- Consequence: the VCT's git history **is** the history of its contexts. Backing up or cloning the root carries contexts only; the link table plus the boot reconcile recreate the machine-local paths on the new machine.
- The tree holds no code, no artefacts and no linked project's history, so it never competes with a project's own repository.

## 5. The materialization contract

The link table is the single source of truth; the filesystem is a derived, best-effort mirror of it.

| Rule | Contract |
|---|---|
| table is truth | `vct_links` decides membership, kind and target; no reader trusts the tree for any of them |
| idempotent | materializing an already-correct point is a no-op — no timestamp churn, no commit, no broadcast |
| additive | a missing entry is created, a stale symlink (wrong target, or a member no longer in the workspace) is replaced or removed |
| never destructive | a real file or real directory in the way is never deleted, moved or overwritten; the point stays metadata-only and the conflict is logged |
| best-effort | a failure (permission, cross-device, unsupported platform, racing writer) is logged and never fails the metadata write or the API call |
| reconcile at boot, then on mutation | the whole table is reconciled when the VCT child starts and after every successful link mutation |
| degraded mode | a platform without symlink support stays metadata-only: points still resolve, `vct:///` contexts still render, ordinary project tasks are unaffected, and the tree simply has no entries |
| never follows links | materialization stats a physical path and never recurses through a symlink, so it can never write inside a linked project |

- A project or reserved point materializes as one symlink; a workspace point materializes as a real directory holding one symlink per **resolved** member, in stored order, named by the member's `id`.
- `:missing` and `:nested` members are skipped, and their stale symlinks are pruned on the next reconcile.
- A workspace's own `CONTEXT.md` is never removed by reconcile — it is committed content, not a member entry.
- `EvoGit.VCT.delete_workspace/1` removes the workspace directory's child symlinks, a regular `CONTEXT.md` and then the now-empty directory (working tree, uncommitted), while each member's own link point stays untouched.
- Only symlinks are ever deleted, never a real tree; a re-point is remove-then-create, and a half-done re-point leaves the point metadata-only for the next reconcile to repair.
- Unlinking a project point removes its symlink.
- Materialization never runs git: only context writes commit (§6.4), so an unchanged tree stays clean.
- A host that cannot create symlinks still degrades (metadata-only) rather than failing the write or the boot.

## 6. Workspace execution

### 6.1 What is executable

- A `vct:///workspaces/<slug>` point resolves to its physical directory and admits a WORKSPACE RUN.
- Admission (`EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/2`, whose second argument is the optional task type and defaults to `nil`, → `admit_workspace_point/2`) sets `:path` to the workspace's resolved OWN path, `:workspace_point`, `:vct_point` and the string-keyed `:workspace` map (`EvoGit.Core.Workspace.to_map/1`), and forces `persistent_state: false`.
- The SESSION installs the actual worktrees and the agent's cwd becomes its workspace directory inside its own worktree of the VCT root (§6.2), so `:path` is a location fact, never the agent's cwd or a member repository.
- An unresolvable point, a workspace with zero resolved members, or one with no usable path is `{:error, :vct_link_unresolvable}` — a point that names no executable location has nowhere to run.
- The point is reconciled (best effort) before its directory is handed to the task, so a first run sees its member symlinks.
- There is NO read-only run model: the run is writable and every member is a writable repository. Nothing in admission sets or reads `:virtual_node`; only the dashboard keeps a legacy reader of that opt on a persisted row, so an old task stays non-pausable.
- A bare project point is an ordinary repository task that additionally prints one VCT line in its location block (§7).
- A genesis task on a workspace point executes in the workspace's PRIMARY member as an ordinary single-repository run.
- A point that is neither a project nor a workspace resolves to nothing and is refused.

### 6.2 Worktrees and the workspace directory

- Every member gets ONE ordinary worktree at `<member_root>/.genesis/workers/worker_T<n>_A<m>`, on branch `evogit-agent-T<n>-A<m>` (`EvoGit.AgentScheduler.WorkspaceWorktrees.ensure_all/5`).
- The branch name is computed ONCE per agent, so it is identical across that agent's members and distinct per subagent.
- Each member worktree is based on a resolvable seeded base for that member when the task carries one, else on that member's HEAD.
- The workspace LEVEL is itself a git repository — the VCT root at `<data_dir>/vct` (`EvoGit.VCT.root_dir/0`) — so the agent gets ONE real worktree of it at `<vct_root>/.genesis/workers/worker_T<n>_A<m>` (`EvoGit.AgentScheduler.WorkspaceWorktree.ensure/5`).
- That worktree is created through the ordinary single-repo pipeline (`EvoGit.AgentScheduler.Worktrees.prepare_new_worktree/5`) with a `repo_id: "vct"` spec on the agent's task-scoped branch, and an existing worktree is reused.
- Creation first ensures `.genesis/` is a line in the VCT root `.gitignore` (existing lines preserved byte-for-byte) and that the repository has a commit, adding ONE empty `vct: initialize workspace tree` commit when it has none.
- The agent's cwd is `<worktree>/workspaces/<slug>` (`WorkspaceWorktree.workspace_dir/2`): one directory symlink per REACHED member (named by member `id`, pointing at that member's own worktree) plus the workspace's own `CONTEXT.md` as a regular file tracked by the VCT repository and committed on that agent's branch.
- Install order (`EvoGit.Agent.Session.WorkspaceInstall.install/5`): member worktrees first (`WorkspaceWorktrees.ensure_all/5`), registered with the `WorktreeManager` with `keep_on_exit: true` — they and their shared branch are the deliverable — before anything can raise; then the VCT worktree, registered SEPARATELY with a NIL branch so an abnormal exit reclaims it; then the process-dictionary facts.
- `EvoGit.Agent.Session.WorkspaceInstall.vct_facts_from_workspace_dir/1` derives `%{worktree:, vct_root:}` from a cwd of the exact shape `<vct_root>/.genesis/workers/worker_*/workspaces/<slug>`, and `nil` otherwise.
- A normal end removes the VCT worktree (`WorkspaceWorktree.destroy/2` from `EvoGit.Agent.Session.terminate/3`): only a STRICT descendant of `<vct_root>/.genesis/workers` is removable (`git worktree remove --force`, then `File.rm_rf/1`, then a prune), and the branch is NEVER deleted because it carries the workspace `CONTEXT.md` commits.
- Crash, kill and shutdown reclamation rides the `WorktreeManager` registration, and `WorkspaceWorktree.framework_root?/2` refuses the VCT root, an ancestor of it, and non-worker paths under `<vct_root>/.genesis`.
- A real repository's working tree is never written; the only writes inside a member repository are the worktree itself, created and reclaimed by the unchanged worktree machinery.

### 6.3 Scope

- A subagent's workspace-relative `node_path` decides its members: `./<member-id>/…` reaches exactly that member, while `./` or an unknown first segment reaches every member of the parent.
- Worktree count therefore scales with agents × reached members, never with fan-out by default.
- A child's member set must be a subset of its parent's, which the scope maths guarantees by construction.
- Node paths stay workspace-relative everywhere; the context chain renders the workspace's own `CONTEXT.md` first, then each reached member's chain read from that member's worktree.
- The workspace stage is read from the agent's own workspace directory, falling back to the workspace's physical directory for the read-only repo-less session.

### 6.4 Write authority and the one exception

- Writes are allowed only under this agent's own member worktrees, with symlinks and real paths resolved (`EvoGit.Agent.Tools.WorkspaceScope.check_scope/1`, reached through `EvoGit.Agent.Tools.Shared.validate_file_scope/4`, realpath check with a depth cap). A path that merely sits lexically under a worktree but resolves outside it is refused.
- At the TOOL layer the workspace directory is not a general write root: outside the context tools nothing under it is writable except through a member symlink.
- `write_context` and `edit_context` are the one exception: they write the `./CONTEXT.md` of the agent's OWN workspace directory (`:workspace_context_root`, whose fallback for the read-only repo-less shape is the workspace's physical path), which `EvoGit.AgentScheduler.WorkspaceDispatch.commit_pending_context/0` commits at completion on the agent's VCT branch with message `workspace: update context for <point>`; a failure returns `nil` and never fails the task.
- Sandbox: the sandbox dispatch's internal workspace grant (`workspace_spec_opts/0` in `EvoGit.Sandbox`) grants `write_roots: [every member worktree, the agent's workspace directory]`, `git_metadata_dir: [member metadata dirs, VCT root metadata dirs]` (one LIST, normalized into `%EvoGit.Sandbox.Spec{git_metadata_dirs: [...]}` with its first entry as the struct's `git_metadata_dir`) and `workspace_write_paths: [the agent's workspace directory]`, which macOS renders as its genesis-scoped write grant instead of the config and data dirs.
- The cwd is the agent's workspace directory, so member content is reachable read-only through the member symlinks while writes land in the member worktrees; at the OS-level SANDBOX layer the grant adds the workspace directory itself as a write root (and its member symlinks resolve into the member worktrees), which is what lets the `CONTEXT.md` commit land.
- A host with no sandbox backend (`EvoGit.Sandbox.None`) enforces nothing at the OS layer: the run is tool-enforced only, and the backend says so once per BEAM.

### 6.5 The task result

- `repos` holds `%{member_id => %{commit_sha, branch_name, base_sha}}` for every member, built in stored order; an unchanged member keeps `commit_sha: base_sha, branch_name: nil`.
- The shared branch name is reported for a member only when that ref points exactly at the committed sha.
- Top-level `commit_sha`/`branch_name` mirror the PRIMARY member (`EvoGit.Runtime.Helpers.workspace_report/4`).
- `vct: %{point, commit_sha, branch_name}` records the workspace point, the workspace-context commit as a short sha (`nil` when nothing changed or the git step failed) and the agent's VCT branch (`nil` when unknown).
- Review renders one card per roster member joined with those facts and merges or rejects per member, while task-level single-repository actions (PR, resume, skill extraction) use the primary member.
- A workspace run is non-pausable (`{:error, :not_pausable}`) and the dashboard offers no follow-up task for it.
- A failed or cancelled run reclaims the VCT worktree while the branch survives, and the `WorktreeManager` destroys the tracked member worktrees; a workspace run has no single restorable repository run to thaw.

## 7. The prompt-teaching contract

A workspace run renders ONE `# Workspace` section as slot 2 of the context block — after the context tree, before repo notes.

| Part of the section | Content |
|---|---|
| facts | `Name`, `VCT point`, `Physical path`, and `Description` when present |
| member table | the ordered columns `id`, role, repo path and cwd-relative path, where the cwd-relative path is `./<id>` and a member without a path shows `(unresolved)` |
| the clause | the workspace is not itself a member repository, yet the cwd IS a git worktree of the VCT root repository (the one holding the workspace surface); `./CONTEXT.md` is the workspace's own context tracked by that repository and the run commits it; `./<member-id>` are directory symlinks into the agent's own member worktrees; git runs per member (`git -C <member-id>/...`, each committing on the task's one branch); every write goes to a member worktree, never a real repository's working tree; the context tools write the WORKSPACE's `CONTEXT.md` |
| authority | one bullet: a ROOT agent owns every member repository, a NESTED agent touches only the members its node path reaches and reports the rest upward |
| delegation | a subagent's node path is workspace-relative, and a narrower node path costs fewer worktrees |

A repository task gets exactly ONE line in its context-tree location block instead:

```
VCT point: '<point>'. This task runs in that point's project repository, not inside the VCT tree.
```

- The line is rendered only when a point resolves, so an unlinked repository task stays byte-identical to a task without a VCT.
- The retired `# Virtual Context Tree` section and `# Linked Projects` table never render, and the prompt tests assert their absence.
- A read-only workspace-scoped Assistant conversation renders `# Workspace` but no context-tree chain: the SelfReflective agent skips the chain, and the section uses `EvoGit.Agents.PromptFragments.workspace_read_only_clause/0` — the same member symlinks for reads, no code writes (changes are delegated by starting a task) and only the workspace's `CONTEXT.md` writable, with no worktree prose.
- The section says where the agent is; it does not duplicate the CONTEXT.md chain, the project list or the tool documentation.
- Degradation: a run with no workspace facts renders no extra-root section at all, following the same "no empty block" rule as the context chain.

## 8. Foreign repositories — removed

The design always carried two spellings of "extra repositories": a workspace's member list and a per-task `foreign_repos` list.
Once the workspace's member list became the only input — the grouping unit for both reads and writes — the second spelling had no work left to do, so its removal was a deletion rather than a redesign.

| Surface | State |
|---|---|
| `%EvoGit.Core.ForeignRepo{}`, `EvoGit.AgentScheduler.ForeignWorktree` | deleted |
| task opt `:foreign_repos` | never admitted and never read; a stored legacy task's key is inert |
| `genesis.toml` `[foreign_repos]` | read and IGNORED by `EvoGit.ProjectConfig.read/1` |
| prompts | gone: no `# Linked Projects` table, no writable-foreign clause, no per-role foreign paragraph |
| dashboard, review, export, RPC | gone: no foreign-repo editor, events, assigns, badges, review derivation or remote mutation |
| `EvoGit.Core.LinkedRoot` | deleted |

- A stored task row or agent archive still carries the old key or column; it is unmapped and unread.
- The retired config section produces ONE warning per config path, latched in `:persistent_term` under a per-path key; `reset_foreign_repos_warning/1` is the test-only seam, and a malformed, empty or absent section is equally harmless.
- `EvoGit.Core.LinkedRoot` is DELETED: the workspace member list is the only multi-root representation and the sole source of extra roots.
- The invariant: there is no third way to express an extra root.

## 9. Rename map

| Old | New |
|---|---|
| table `vct_mounts` | table `vct_links` |
| `RemoteAPI.mount_project/2`, `RemoteNode.mount_project/3` | `link_project` |
| status key `:mounted` | `:linked` |
| the retired filesystem word | link, link point, physical path |

- The frozen migration files keep their names: `…000007_vct_mounts` creates `vct_mounts`, `…000011_vct_workspace_mounts` adds the workspace columns, and `…000012_vct_links` renames the table in place. Columns and semantics are unchanged, so it is a rename rather than a rebuild.
- The old names are removed, not aliased: a stale caller fails to compile. The one surviving old identifier is the RPC name `mount_project/2`, which the dashboard falls back to for a remote node that predates `link_project`.
- New prose, new identifiers and new UI copy say link.
- `EvoGit.VCT.forget/1` keeps its name; the management verb is "unlink" (§11, question 1).

## 10. Status

"Implemented" means shipped in the core in the same step as this record.
"Planned" means the design is agreed and nothing in the code may depend on it yet.

| Area | Status | Justification |
|---|---|---|
| vocabulary and rename map (§2, §9) | Implemented | `link/2`, `ensure_link/3`, `link_for_path/1`, `physical_path/1`, `link_target/1`, `reconcile/0`, `root_dir/0`, `%EvoGit.VCT.Link{}`, `EvoGit.VCT.Links`, `Table.project_links/1`/`workspace_links/1`, the `vct_links` table (migration 12), RPC `link_project` and the `:linked` status key carry the link vocabulary |
| physical path, root repository, materialization (§3–§5) | Implemented | a point's physical path is the VCT root joined with its own segments; `EvoGit.VCT.Root` keeps `<data_dir>/vct/` a git repository with the context-only `.gitignore`; a project or reserved point materializes as a symlink, a workspace point as a real directory of member symlinks, best effort at boot and on every mutation |
| workspace execution (§6) | Implemented | one ordinary worktree per reached member (`EvoGit.AgentScheduler.WorkspaceWorktrees`), a real worktree of the VCT root per agent (`EvoGit.AgentScheduler.WorkspaceWorktree`), install and registration (`EvoGit.Agent.Session.WorkspaceInstall`), member-worktree write scope, per-member commits plus the workspace-context commit (`EvoGit.AgentScheduler.WorkspaceDispatch`) and the `repos`/`vct` report (`EvoGit.Runtime.Helpers.workspace_report/4`) |
| task → workspace linkage | Implemented | migration `20260815000013_task_workspace_linkage` adds `tasks.linked_workspace_point`; `EvoGit.VCT.TaskLinkage.link_all_safe/2` fills it at boot from `EvoGit.VCT.init/1` in ONE `EvoGit.Store.link_tasks_to_workspaces/2` call without touching execution semantics, and `EvoGit.VCT.SlugRepair` (`mix vct.workspace set-slug`) is the one slug-repair path, persisting the row and rewriting the column plus the `$.vct_point`/`$.workspace_point`/`$.workspace.point` keys through `EvoGit.Store.relink_workspace_point/2` |
| prompt teaching (§7) | Implemented | `EvoGit.Agent.WorkspacePrompt` renders the ONE `# Workspace` section, and a repository task's location block renders the single VCT line |
| `foreign_repos` removal (§8) | Implemented | the struct, the foreign-worktree module, the task opt, the prompt block and every dashboard/RPC surface are deleted; `[foreign_repos]` is dropped with one warning per config path |
| remote `vct://<host>/…` links, global-context UI, capability links, nested links | Planned | unchanged from `virtual-tree.md` §12 |

**Known gaps in the implemented set** (deliberate, recorded so nobody re-derives them):

- **No per-context-write commit.** A context write is just a file write; the ONE commit happens at completion. A task that dies before completion can leave a written `CONTEXT.md` uncommitted in the VCT root.
- **`EvoGit.Sandbox.None` enforces nothing at the OS layer.** On a host with no sandbox backend the run is tool-enforced only, and the backend logs one explanatory line per BEAM.
- **The VCT branch is never deleted.** Every workspace agent leaves one branch in the VCT repository because it carries that run's workspace `CONTEXT.md` commits (by design, it is part of the deliverable), so the repository accumulates one branch per agent.
- **The linkage and the workspace backfill run only at boot**, so a task started or a project linked at runtime waits for the next boot to be annotated or to become a workspace.
- **`EvoGit.TaskCommitGraph.member_entries/1`, `member_entry/2` and `task_repo_path/1` have no production caller** — the dashboard builds per-member entries itself.
- **No live-LLM end-to-end test.** The contract is pinned against admission, the sandbox spec, the report builder and the context commit with test seams (`:workspace_run_fun`, a `:vct_root` override), not against a real model run.

- Verify against the code when this table and `EvoGit.VCT` disagree: the record states the contract, the modules state what compiled.
- The degraded (metadata-only) mode is implemented as degradation, not as a feature: no surface promises a materialized tree on a host that cannot create symlinks.

## 11. Open questions

1. Should `forget/1` become `unlink/1` so the API matches the vocabulary, or does the verb stay `forget` because the UI says "Forget project"?
2. How visible must degraded materialization be: a dashboard warning, a refusal to run a workspace whose member symlinks are missing, or only a log?
3. On deleting a workspace its tracked `CONTEXT.md` is removed from the working tree, uncommitted — should a removed workspace's context move into a history namespace instead?
4. Should a workspace run's VCT branch be reclaimed after review or merge, or does one branch per agent stay in the VCT repository for good?
