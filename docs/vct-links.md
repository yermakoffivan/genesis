# VCT Links — the materialized link tree, virtual nodes, and the retirement of foreign repositories

Status: **implemented** — the VCT is no longer a pure metadata namespace: a link point is materialized inside `<data_dir>/vct/`, and a workspace point is an executable, read-only virtual node.
This is the authoritative record for the link vocabulary, the physical-path rule, the root repository, the materialization contract, virtual-node execution, the prompt-teaching contract and the convergence with `foreign_repos`.
`virtual-tree.md` remains the base record for the namespace, the URL format, storage, context rendering and migration history; it points here for everything this step adds, and this record takes its §3 (URL format) and §4 (storage) as given.
Read both before changing `EvoGit.VCT`, `EvoGit.VCT.Table`, task admission, the sandbox spec, a role prompt, or anything that passes `foreign_repos`.

## 1. Intent and non-goals

Intent: make a `vct:///…` point a location a process can actually `cd` into, not only a name in a table.

Three consequences drive the step:

1. **The tree becomes inspectable.** Opening `<data_dir>/vct/` shows the same structure the URLs describe, so an operator or an agent can look at the tree instead of querying the API.
2. **A workspace becomes runnable.** A task can start on a virtual node and read across its linked projects, which is what makes a workspace useful rather than descriptive.
3. **`foreign_repos` becomes a second spelling of the same idea**, so its eventual removal is a deletion, not a redesign.

Non-goals:

- **No filesystem feature beyond ordinary symlinks.** No FUSE, no overlay, no namespaces, no per-link worktrees, and no change to where an ordinary project task runs.
- **The VCT root is never a code repository.** Linked projects keep their own git repositories; the VCT repository tracks contexts only (§4).
- **No writes through a virtual node.** There is no "edit a linked project via the VCT" path; a write goes through the project's own point and its own task.
- **No bytes move.** The tree copies and mirrors nothing, so it is not a backup or a portability mechanism for content.
- **No remote links.** `vct://<host>/…` stays rejected.
- **`foreign_repos` is not removed in this step.** It keeps working and is documented as legacy (§8).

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
| virtual node | a point that is executable but owns no git repository — today every workspace point (§6) |
| materialize | create a point's physical path: a symlink, or a real directory for a workspace |
| metadata-only | the degraded state where the table holds a point but nothing was materialized on disk (§5) |

The retired word survives in exactly two places: the architecture paragraph below, and the rename table in §9, which necessarily names the old symbols being replaced.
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
- The point's `kind` decides the on-disk form: a project point and a reserved system point are a **symlink**; a workspace point is a **real directory** holding one symlink per resolved member.

Worked example with `<data_dir> = ~/.local/share/genesis`, project `genesis` at `/home/me/Source/genesis` and project `docs` at `/home/me/Source/genesis-doc`:

| Point | Physical path | On disk |
|---|---|---|
| `vct:///` | `~/.local/share/genesis/vct` | real directory, the VCT git repository |
| `vct:///projects/genesis` | `…/vct/projects/genesis` | symlink → `/home/me/Source/genesis` |
| `vct:///projects/genesis/apps/evo_git` | `…/vct/projects/genesis/apps/evo_git` | not created; reads resolve through the symlink |
| `vct:///projects/docs` | `…/vct/projects/docs` | symlink → `/home/me/Source/genesis-doc` |
| `vct:///workspaces/foobar` | `…/vct/workspaces/foobar` | real directory, tracked by git, holds the node's `CONTEXT.md` |
| `vct:///workspaces/foobar/genesis` | `…/vct/workspaces/foobar/genesis` | symlink → `/home/me/Source/genesis` |
| `vct:///workspaces/foobar/docs` | `…/vct/workspaces/foobar/docs` | symlink → `/home/me/Source/genesis-doc` |
| `vct:///genesis-source` | `…/vct/genesis-source` | symlink → the source checkout (`EvoGit.SelfReflectiveSource.source_dir/0`) |

- A workspace member's symlink name is the member project's name (the last segment of its point).
- A member that does not resolve gets no symlink and keeps its `:missing` report; a member removed from the workspace loses its symlink on the next materialization.

## 4. The root repository

`<data_dir>/vct/` is **always** a git repository, created at boot (idempotent — an existing `.git` is reused, never re-initialized).
It is empty except for the context files and the materialized entries.

Boot order: the VCT child starts after `EvoGit.Store` (its link table lives there) and before `EvoGit.TaskRegistry`; at start it ensures the root repository, writes the `.gitignore` when absent, and reconciles materialization for the whole table (§5).

The repository is CONTEXT-ONLY and portable:

| Path in the tree | Committed | Why |
|---|---|---|
| `CONTEXT.md` (the root) | yes | the global context level |
| `workspaces/<slug>/CONTEXT.md` | yes | the virtual node's own context |
| any other `CONTEXT.md` at a real path | yes | context is the VCT's only content |
| `projects/<name>` (symlink) | never | a machine-local target, ignored by `projects/` |
| `genesis-source` (symlink) | never | the same reason |
| `workspaces/<slug>/<member>` (symlink) | never | the same reason |
| anything reached through a symlink | never | a linked project is committed in its OWN repository |

The `.gitignore` written at boot, only when absent:

```
projects/
genesis-source
workspaces/*/*
!workspaces/*/CONTEXT.md
```

- The negation is what keeps a workspace's own `CONTEXT.md` tracked while its member symlinks are ignored.
- `.gitignore` never learns a machine-local path: the same ignore file is correct on every host.
- Consequence: the VCT's git history **is** the history of its contexts, one commit per context write. Backing up or cloning the root carries contexts only; the link table plus the boot reconcile recreate the machine-local paths on the new machine.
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

- A re-point is remove-then-create; a half-done re-point leaves the point metadata-only and the next reconcile repairs it.
- Unlinking a project point removes its symlink.
- Unlinking a workspace removes only its member symlinks; its directory and its committed `CONTEXT.md` are left in place, because they are real tracked content.
- Materialization never runs git: only context writes commit (§6.3), so an unchanged tree stays clean.

## 6. Virtual nodes — executable and read-only

### 6.1 What is executable

- A task started on a workspace point runs with the workspace's physical path as its working directory.
- There is **no worktree, no branch and no merge**: nothing is cloned, nothing is checked out, there is no completion merge and no worktree to reclaim. The agent works inside the VCT tree, whose linked projects appear in front of it as symlinks.
- A point that resolves to a real project is executable in the ordinary way — it simply runs in that project's repository through the unchanged worktree/branch/merge path. The VCT supplies the location name and nothing else.
- A point that names nothing — no link row, an unparseable `vct:` binary, a dead VCT server — is refused with `{:error, :vct_link_unresolvable}`; there is nowhere to run.
- The workspace node is reconciled (best effort) before its directory is handed to the task, so a first run sees its member symlinks.
- A virtual-node task is NOT pausable (`{:error, :not_pausable}`) and is non-persistent (`persistent_state` forced `false`): there is no worktree to snapshot and no agent state to thaw.
- Its subagents inherit the node: the virtual-node read-only marker is on for every role the task dispatches, not only the root agent.

### 6.2 The read-only rule

| Layer | Blocked | Still allowed |
|---|---|---|
| tool dispatch | every write tool — `shell`, `write`, `edit`, `create`, `mkdir`, `skills` — refused with a read-only error naming the node | `read`, search/`rg`, listing, read-only git commands, the context tools |
| sandbox | no writable root inside the node's physical path, and no writable root for any link target | reads anywhere, plus temp/work directories outside the node |

**Why both layers.**

- Dispatch is what the model sees: a refusal that explains the rule is a usable signal, and it covers every tool before anything is spawned or approved.
- The sandbox is what the OS enforces: a permitted tool that shells out internally, or a bug in dispatch, still cannot write through the node, and a linked project is safe even if the agent finds a path the tool layer does not model.
- Neither layer is sufficient alone: dispatch can be bypassed by anything that reaches the filesystem directly, and the sandbox alone gives the model an opaque failure instead of a rule it can follow.

### 6.3 The one exception — the context tools

- `write_context` and `edit_context` stay available in a virtual node, so the agent can evolve the node's own context.
- They only ever write the node's own `CONTEXT.md` (and a `CONTEXT.md` in a real subdirectory of the node); they remain subtree-confined exactly as in `context-scopes.md`, and a virtual node's subtree is its physical path, so one node can never write another node's context — `EvoGit.Agent.Tools.Shared.validate_file_scope/4` also stops a context write escaping the node directory through a member symlink.
- A context write itself commits nothing; materializing it into git history is the completion-time commit below.
- On completion `EvoGit.Runtime.VirtualNode` stages ONLY the node's own physical path in the VCT root repository and commits it (`vct: update context for <point>`) from Elixir, never through the agent's sandbox (the agent cannot write `.git`). An empty commit (the agent only read) records a `nil` SHA, and any git failure is logged without failing the task.
- The commit SHA is recorded on the task result, so a context change is auditable after the task ends.

### 6.4 The task result

- A virtual-node task produces no code diff: its auditable artefact is the VCT commit, so the result carries `vct: %{"point" => point, "commit_sha" => short_sha | nil}`, a `nil` top-level `commit_sha`/`branch_name`/`tag` and `repos: %{}` — no review surface may treat the node as a repository.
- Cancellation has nothing to roll back — there is no worktree and no branch, and a VCT commit already made stays in the VCT repository.

## 7. The prompt-teaching contract

Every agent prompt gains one short, fixed-shape VCT section, appended by the same context assembly that renders the in-tree chain; it never replaces or reorders that chain.

| Part of the section | Project task | Virtual-node task |
|---|---|---|
| the concept, in one or two sentences: a `vct:///` point is a location name, the bytes live at the physical path, a linked project appears as a symlink | yes | yes |
| the VCT point the agent is working in | yes | yes |
| that point's physical path | yes | yes |
| the read-only rule and its one exception (the context tools) | no | yes |

- The section says where the agent is; it does not duplicate the CONTEXT.md chain, the project list or the tool documentation.
- It is rendered from the resolved point, so an agent working in a subdirectory of a linked project sees the containing point and the point's physical path, not a path of its own.
- Degradation: when no point resolves (a repo-less task, or a dead VCT server) the section is omitted entirely rather than rendered with empty fields — the same "no empty block" rule the context chain follows.
- Node paths stay relative everywhere else: the section introduces the point and the physical path, and nothing downstream may substitute a `vct:///` URL for a node path.
- A project task's tool set is unchanged; the teaching section only names the location.

## 8. Foreign repositories — converging, not yet removed

`foreign_repos` works and stays. It is the LEGACY INPUT ADAPTER: it contributes roots to the same representation a workspace's members produce, and nothing removes it, its configuration key or its task option.

Both inputs express the same thing — extra read-only roots handed to one agent — so maintaining two pipelines would double every future change.
They therefore funnel through ONE internal representation: an ordered list of read-only roots, each with a name, an absolute OS path and a validity fact, rendered by one prompt block and granted by one sandbox rule set.

**What converges now:**

| Concern | One representation |
|---|---|
| extra roots for a task | the ordered read-only root list |
| prompt | its single rendering |
| sandbox | the same read grants |
| dispatch | the same read-only enforcement |

- `%EvoGit.Core.LinkedRoot{}` is the ONE downstream shape: `from_foreign_repos/1` adapts `%EvoGit.Core.ForeignRepo{}` structs or maps, `from_workspace_members/1` adapts resolved members, and `for_task/2` is the single entry point — it concatenates both lists, dedupes by normalized absolute path (foreign repos first) and returns the points that resolved to nothing.
- A workspace member contributes a root when it resolves; a `:missing` member contributes nothing and is reported to the agent, never silently dropped.
- A member root is read-only by construction; a `foreign_repos` root keeps its `writable` flag, which is the one semantic difference the representation carries.
- Every VCT read behind the funnel (`link_for_path/1`, `link_target/1`, `physical_path/1`) is total, so an unreachable VCT degrades to `nil` instead of raising.

**What stays dual deliberately:**

| Still separate | Why |
|---|---|
| task-option shape | `foreign_repos` is a documented API and configuration surface; changing it is a breaking change with no user value yet |
| storage | a workspace's members live in `vct_links.members`; a foreign repo is per-task input and is never persisted as a link |
| UI | the task form and the Projects surface are different surfaces with different lifecycles |
| prompt block | not dual: ONE `# Linked Projects` table renders both inputs; only the input shape stays separate |
| writability | a member is always read-only; a foreign repo may be writable |

**What a future removal step must touch** (a checklist, not this step):

1. The configuration schema and its validation for the `foreign_repos` key, plus the user-facing docs for it.
2. Task opts, `RuntimeOpts` and task-creation admission.
3. `%EvoGit.Core.ForeignRepo{}` and every consumer of it, including `EvoGit.Core.LinkedRoot.from_foreign_repos/1`.
4. `EvoGit.Agent.ContextBuilder`'s `# Linked Projects` block and its tests.
5. `EvoGit.Sandbox.Spec` read grants, and any per-backend renderer that special-cases a foreign root.
6. Agent tools and commands that list foreign roots.
7. The dashboard task form, task detail and any review surface that shows them.
8. Persisted task facts, plus a migration if a stored column holds them.
9. Docs: `virtual-tree.md`, this record, the `apps/evo_git` CONTEXT.md tree, and any guide that mentions the key.
10. A deprecation window — keep reading the old key with a warning for one release, then delete it.

Until then the invariant holds: no third way to express an extra root, and no new code reading `foreign_repos` directly instead of the single internal representation.

## 9. Rename map

The link vocabulary is carried through the core symbols, not only through prose.

| Old | New |
|---|---|
| `EvoGit.VCT.mount/2` | `EvoGit.VCT.link/2` |
| `EvoGit.VCT.ensure_mount/3` | `EvoGit.VCT.ensure_link/3` |
| `EvoGit.VCT.mount_for_path/1` | `EvoGit.VCT.link_for_path/1` |
| `%EvoGit.VCT.Mount{}` | `%EvoGit.VCT.Link{}` |
| `EvoGit.VCT.Mounts` | `EvoGit.VCT.Links` |
| `EvoGit.VCT.Table.project_mounts/1` | `EvoGit.VCT.Table.project_links/1` |
| table `vct_mounts` | table `vct_links` (migration 12) |
| `RemoteAPI.mount_project/2`, `RemoteNode.mount_project/3` | `link_project` |
| `EvoGit.SelfReflectiveSource.system_mounts/0` | `system_links/0` |
| start option `:system_mounts` | `:system_links` |
| status key `:mounted` | `:linked` |

- Migration 12 renames the table in place; columns and semantics are unchanged, so it is a rename rather than a rebuild, and the workspace columns from migration 11 stay exactly as they are.
- The old names are removed, not aliased: a stale caller fails to compile, which is the point of the rename.
- `EvoGit.VCT.forget/1` keeps its name; the management verb is "unlink" (§11, question 1).

## 10. Status

"Implemented" means shipped in the core in the same step as this record.
"Planned" means the design is agreed and nothing in the code may depend on it yet.

| Area | Status | Justification |
|---|---|---|
| vocabulary and rename map (§2, §9) | Implemented | `link/2`, `ensure_link/3`, `link_for_path/1`, `physical_path/1`, `link_target/1`, `reconcile/0`, `root_dir/0`, `%EvoGit.VCT.Link{}`, `EvoGit.VCT.Links`, `Table.project_links/1`/`workspace_links/1`, the `vct_links` table (migration 12), RPC `link_project` and the `:linked` status key carry the link vocabulary |
| physical-path rule (§3) | Implemented | a point's physical path is the VCT root joined with its own segments, and `physical_path/1` is the accessor |
| root repository (§4) | Implemented | `EvoGit.VCT.Root` creates `<data_dir>/vct/` as a git repository from boot with the context-only `.gitignore`, so it tracks contexts and never a link target |
| materialization contract (§5) | Implemented | a project or reserved point materializes as a symlink, a workspace point as a real directory of member symlinks; boot and `reconcile/0` materialize the whole table best-effort and the table stays truth |
| virtual nodes and the read-only model (§6) | Implemented | a workspace point resolves to its physical directory plus `:virtual_node: true` and runs with no worktree, branch or merge; every write tool is refused at dispatch (`maybe_block_virtual_node/5`) and the sandbox spec grants no writable root (`:read_only_cwd`, `:write_roots` emptied, `:git_metadata_dir` nil) |
| prompt teaching (§7) | Implemented | `EvoGit.Agent.ContextBuilder` renders ONE `# Virtual Context Tree` section per prompt, with the read-only paragraph plus the linked members only for a virtual node |
| linked-root funnel (§8) | Implemented | `EvoGit.Core.LinkedRoot` (`from_foreign_repos/1`, `from_workspace_members/1`, `for_task/2`) turns both inputs into one ordered root list feeding one `# Linked Projects` table and one sandbox grant |
| `foreign_repos` retention (§8) | Implemented, legacy input | the key, the task option and the struct still work and still reach the same funnel |
| removal of `foreign_repos` (§8 checklist) | Planned | deliberately a later step; nothing here deletes a foreign repo or its configuration key |
| remote `vct://<host>/…` links, global-context UI, capability links, nested links, a dashboard entry for a virtual node | Planned | unchanged from `virtual-tree.md` §12 |

**Known gaps in the implemented set** (deliberate, recorded so nobody re-derives them):

- **No per-context-write commit.** A context write inside a virtual node is just a file write; the ONE commit happens at completion, staging the node's own directory. A task that dies before completion can leave a written `CONTEXT.md` uncommitted in the VCT root.
- **`EvoGit.Sandbox.Background` is unchanged.** A background/detached start inside a virtual node is refused by tool dispatch (the `shell` tool is a write tool there), not by a detached-job spec rule.
- **Windows enforces nothing at the OS layer.** `EvoGit.Sandbox.None` cannot render a read-only cwd (it logs one explanatory line per BEAM), so there a virtual node is tool-enforced only; Linux emits the cwd read-only, bwrap drops the read-write bind and macOS emits no read-write rule.
- **`EvoGit.Review.default_merge_target/1` is not nil-guarded.** A virtual node's result carries `repos: %{}`, so no review surface resolves a merge target for it today; a direct call on the node would simply find no branch.
- **`foreign_repos` is still present** as the legacy input adapter (§8).
- **No live-LLM end-to-end test.** The contract is pinned against the dispatcher, the sandbox spec and the completion commit with test seams (`:virtual_node_run_fun`), not against a real model run.

- Verify against the code when this table and `EvoGit.VCT` disagree: the record states the contract, the modules state what compiled.
- The degraded (metadata-only) mode is implemented as degradation, not as a feature: no surface promises a materialized tree on a host that cannot create symlinks.

## 11. Open questions

1. Should `forget/1` become `unlink/1` so the API matches the vocabulary, or does the verb stay `forget` for projects because the UI already says "Forget project"?
2. What should a workspace do with two members whose points share a last segment — reject the member, suffix the symlink name, or link only the first?
3. How visible must degraded materialization be: a dashboard warning, a refusal to start a virtual node whose member symlinks are missing, or only a log?
4. On unlinking a workspace, does its committed `CONTEXT.md` stay an orphaned context at its old physical path, or move into a history namespace?
5. When `foreign_repos` is finally removed, does a writable foreign repo become a linked project with its own task, or does the writability dimension disappear with it?
6. Once the dual input is gone, does "read-only" stay absolute for a virtual node — no git write inside a linked project even when only that project's own task could legitimately make it?
