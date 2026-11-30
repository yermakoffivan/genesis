# Workspace Model — a project is a workspace of git repositories

Status: **authoritative spec, phase 2 in progress.**
This record defines the target model in which a **project IS a workspace**: one or more real git repositories behind one editable project name, executed as ONE agent scope.
It supersedes the read-only virtual-node rule in `docs/vct-links.md` §6 for workspaces and retires `foreign_repos` entirely (`docs/vct-links.md` §8 checklist).
`docs/virtual-tree.md` stays authoritative for the `vct:///` namespace, storage and materialization; this record takes its §3/§4 as given and only changes what a workspace IS and how it runs.
Read this before changing `EvoGit.VCT`'s workspace surface, task admission, the runtime phases, the sandbox spec, a role prompt, the review surface, or any code that reads `foreign_repos`.

## 1. The model

| Concept | Definition |
|---|---|
| workspace | the project unit: one immutable `slug`, one editable display `name`, optional `description`, and an ORDERED member list of at least one git repository |
| member | a real git repository in a workspace; carries a stable `id`, an optional `point` (`vct:///projects/<n>`), an absolute `path`, and a `role` |
| primary member | the FIRST member (`role: "primary"`); the workspace's default repo for legacy single-repo facts (top-level `commit_sha`/`branch_name`, PR/issue actions) |
| project point | `vct:///workspaces/<slug>` — the workspace's link point and the one task/session admission value |
| physical path | `<data_dir>/vct/workspaces/<slug>` — a real directory inside the VCT root repository that holds one symlink per member |

- The `slug` is the point's last segment and is **immutable**: renaming a workspace changes `name` only, never the point, never storage keys, never drafts.
- `name` defaults at creation to the FIRST member's repository directory name (`Path.basename/1`); the user may rename it at any time.
- `id` is derived from the member repository's directory name, suffixed `-2`, `-3` … on collision inside one workspace, and is stable for the life of the membership.
- The first member is also the workspace's creation repo: creating a workspace requires at least one member, and opening an existing repository as a project means creating (or finding) the workspace whose member list contains that repository.
- A workspace never owns an OS path of its own: its members own paths; `vct:///projects/<n>` links remain the canonical registration of a repository and are what a member points at when it is linked.
- Existing single-repo projects are backfilled at boot: every `vct:///projects/<n>` link not already referenced by a workspace becomes the primary member of an idempotently created workspace (`slug` = the repo link name, `name` = its basename). Re-running the backfill is a no-op.
- Members are host-local paths by construction; the VCT root repository stays context-only (`docs/vct-links.md` §4). Materialization keeps one symlink per resolved member named after the member's `id`.

## 2. Lifecycle and API

Workspace management is a first-class core surface, mirrored by `EvoGit.RemoteAPI`/`EvoGit.RemoteNode`, the dashboard and the CLI.

- `EvoGit.VCT.create_workspace(name, description, members, opts \\ [])` — `members` is a non-empty ordered list of `%{"point" => …}` / `%{"path" => …}` refs; the first is primary. `name` is the display name (callers default it to the first repo's basename); `opts` may pin the `slug`. Slug-keyed idempotent upsert, ordered-member-faithful.
- `EvoGit.VCT.rename_workspace(point, name)` — display-name only; point and members untouched.
- `EvoGit.VCT.set_workspace_description(point, description)`.
- `EvoGit.VCT.add_workspace_member(point, ref, opts \\ [])` / `remove_workspace_member(point, member_id_or_ref)` / `reorder_workspace_members(point, member_ids)` — membership edits re-materialize the workspace directory and never move the point.
- `EvoGit.VCT.delete_workspace(point)` — removes the workspace link row; members and their links are untouched.
- `EvoGit.VCT.workspace_entries/1,2` returns every workspace with `slug`, `name`, `description`, ordered resolved `members` (`id`, `role`, `name`, `path`, `point`) and unresolved `missing` refs, in ONE call.
- `EvoGit.VCT.workspace_for_path(path_or_point)` returns the workspace that owns a repository path or member point, so the dashboard can open a repo as its project.
- The dashboard's project surface lists workspaces only (one row per project, by `name`); repository links are an implementation detail created while adding a member.
- CLI: `mix vct.workspace list|show|create|rename|add-member|remove-member` covers the same operations.

## 3. Execution — the agent starts at the workspace level

A task or interactive session admitted on a workspace point is a **workspace run**: the root agent sits one directory above every member repository and is responsible for all of them.

- Admission: `vct:///workspaces/<slug>` resolves to the workspace physical directory and sets `:workspace` facts (`:workspace_point`, ordered `:workspace_members` with ids/roles/paths). It is no longer a `:virtual_node` read-only run. An unresolvable point is refused with `{:error, :vct_link_unresolvable}`.
- Worktrees: every member receives ONE ordinary worktree inside its own repository (`<member_root>/.genesis/workers/<worker>`), on ONE branch name shared across the members, based on the member's current HEAD. Real repository working trees are never written.
- Working directory: the root agent's cwd is a private per-agent **workspace view directory** outside the VCT tree, containing one directory symlink per member (named by member `id`) pointing at that agent's worktree for the member. The view directory also exposes the workspace's own `CONTEXT.md`; it is not a git repository.
- Member scope per agent: the ROOT agent gets every member's worktree. A subagent gets only the members its `node_path` reaches (a node path inside `./<member-id>/…` scopes it to that member); a subagent at the workspace root gets all members. Worktree count therefore scales with actual scope, never with fan-out by default.
- Context: `node_path` is workspace-relative (`"./"` = the workspace itself, `"./<member-id>/src"` = inside a member). The context chain renders the workspace's own `CONTEXT.md` (Shared for descendants) followed by each reached member's `CONTEXT.md` chain read from its worktree. A member's chain is never duplicated per repo in the prompt.
- Prompt teaching: ONE `# Workspace` section per prompt (replacing `# Virtual Context Tree` and the retired `# Linked Projects` table) states the workspace display name, its VCT point, its physical path, the ordered member table (`id`, role, repo path, cwd-relative path), that the workspace root is not a git repository, and that git commands must be run per member. Workspace runs add the rule that writes go to member worktrees and the context tools write the workspace's own `CONTEXT.md`.
- Write authority: members are WRITABLE (this replaces the legacy writable-foreign-repo model). File-scope enforcement resolves symlinks/real paths, so a write is allowed only under a member worktree of THIS agent unchanged. The workspace node directory is writable only through the context tools (`write_context`/`edit_context`), which stay subtree-confined to the workspace point and commit to the VCT root repository.
- Sandbox: write roots are the agent's member worktree paths (plus the workspace context file through the context tools); git metadata access covers EVERY member worktree, not one. Hosts without a sandbox stay tool-enforced and say so.
- Completion: each member worktree is committed; one branch per changed member (the SAME branch name across members) is created at that member's commit; the result carries `repos: %{member_id => %{commit_sha, branch_name, base_sha}}` with the primary member's facts mirrored into the top-level `commit_sha`/`branch_name`, plus `vct: %{"point", "commit_sha"}` for the workspace-context commit. A member without changes keeps an entry with a nil branch, so review can show "no changes" per repo.
- Review: one card per member from the result's `repos` map; merge/reject per member; task-level actions that need one repository (PR, resume, extract skills) use the primary member.
- Pause/resume: workspace runs are NOT pausable in this version (`{:error, :not_pausable}`) and are forced non-persistent; a workspace with one member is still a workspace run.
- Interactive sessions: an interactive task started on a workspace point uses the same workspace runtime (worktrees, writable members). A project-scoped Assistant conversation is workspace-scoped read-only: it sees the point, the member table and read access to the member repositories, spawns tasks for changes, and gets no worktrees of its own. The general `/assistant` session stays repo-less.
- Genesis tasks remain repository-scoped: a genesis task on a workspace runs in the primary member and reports it like an ordinary repo task.

## 4. Retirement of `foreign_repos`

`foreign_repos` is REMOVED, not deprecated in parallel: the workspace member list is its only replacement.

| Surface | Target |
|---|---|
| `%EvoGit.Core.ForeignRepo{}` | deleted; `EvoGit.Core.LinkedRoot` is built from workspace members only |
| `EvoGit.AgentScheduler.ForeignWorktree` | deleted; member worktrees are the one mechanism |
| task opt `:foreign_repos` | deleted from admission, `RuntimeOpts`, dispatch/spec plumbing, archive writers and `@atomized_opt_keys` |
| `genesis.toml` `foreign_repos` | unknown-key tolerant: read and IGNORE with ONE deprecation warning; never forwarded, never merged |
| prompts (`# Linked Projects`, writable-foreign clauses, per-role foreign paragraphs) | deleted; the `# Workspace` section and the role authority statement replace them |
| dashboard foreign-repo editor/events/assigns/sessionStorage, review's foreign derivation, task-card foreign badges | deleted; replaced by workspace member management and the result `repos` map |
| `RemoteAPI`/`RemoteNode`/MCP surfaces naming foreign repos | deleted; workspace member mutations replace them |
| docs (`vct-links.md` §8, `virtual-tree.md`, app CONTEXT.md trees, guides) | rewritten to the workspace model |

A stored task created by an older build may still carry `:foreign_repos` in its opts; such a task renders no extra repos and no surface reads the key.

## 5. Non-goals

- No change to where a member repository's own worktree lives, and no direct writes into a real repository's working tree.
- No nested workspaces; a workspace member is a repository, never another workspace.
- No per-member writability flag — every member is writable; read-only sharing is a plain repository the user never adds.
- No workspace-level git repository: the VCT root tracks contexts only.
- No pause/resume or durable agent-state checkpoints for workspace runs in this version.
- No remote (`vct://<host>/…`) workspaces.

## 6. Acceptance

- A workspace can be created from one repository, renamed, and given more repositories; the point never changes; members materialize as symlinks.
- A task started on a workspace point creates one worktree per member, a cwd above them, per-member commits/branches and a `repos` map review can render.
- No production code reads `foreign_repos`, the struct/module are deleted, and a `genesis.toml` still carrying the key boots with one warning and no extra roots.
- The dashboard project surface lists workspaces, opens a repository as its workspace, edits the name, adds/removes repositories, and starts tasks at the workspace level; review, task cards and export show one entry per member.
- `mix format --check-formatted`, `mix compile --warnings-as-errors` and the umbrella test suite are green.

## 7. Open questions (recorded, not blocking)

1. When a member's point is unlinked, does the workspace row keep the path ref and report it `missing`, or drop the member?
2. Does a second agent (subagent) need a writable worktree for a member another agent of the same task is editing? Today each agent's worktree is isolated and results are merged by the parent.
3. Should a workspace run record a `base_sha` per member in the task row (new table) or keep the whole per-repo fact in the result JSON?
