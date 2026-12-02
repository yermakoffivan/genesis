# The Virtual Context Tree (VCT)

Status: **implemented**, and materialized.
A canonical `vct:///…` point names a location, the link table binds it to an absolute OS path, and the point exists on disk inside `<data_dir>/vct/` — a symlink for a project or a reserved point, a real directory of symlinks for a workspace.
The design's filesystem/VFS analogy is stated in exactly one place — `docs/vct-links.md` §2 — and is deliberately not repeated here.
Its scope is the project registry (`vct:///projects/<name>`), the **workspace** grouping unit over it (`vct:///workspaces/<slug>`, §9) and the reserved system link `vct:///genesis-source` (Genesis's own source checkout, §8).
`docs/vct-links.md` is the authoritative record for the materialized tree and the link vocabulary; `docs/workspace-model.md` is the authoritative record for the workspace model — a workspace grouping one or more projects — its execution, the prompt-teaching contract and the retirement of `foreign_repos`; this record owns the namespace, storage, context rendering, the registry API and the migration history.

This record replaces the earlier heavyweight proposal (workspace rootfs, a symlink farm per agent, shared pinned read-only views, per-link review) with ordinary symlinks in one tree plus an executable workspace that runs ONE agent over its member repositories.

## 1. Scope

The VCT provides six things and nothing more:

1. A canonical, parseable **namespace** for repositories (`vct:///projects/<name>`) — `EvoGit.VCT.Path`.
2. A machine-local **link registry** (SQLite `vct_links` in the task store) binding those points to absolute OS paths — `EvoGit.VCT`, `EvoGit.VCT.Link`, `EvoGit.VCT.Links`, `EvoGit.VCT.Table`.
3. A **materialized root** at `<data_dir>/vct/` — always a git repository (`EvoGit.VCT.Root`), never a code repository — where every point has a physical path, synced by `EvoGit.VCT.Materialize` (`vct-links.md` §3–§5); its tracked content stays context-only, and its WORKTREES are where workspace runs execute (§9.3).
4. A **spatial-dimension annotation** (`%EvoGit.Core.ContextNode{}.vct_path`) and an optional **global context level** rendered ahead of the in-repo context chain.
5. One **reserved system link** at `vct:///genesis-source`, giving Genesis's own source checkout a VCT identity (§8).
6. One **workspace** above project links — a workspace at `vct:///workspaces/<slug>` with an ordered member list of real git repositories, materialized as a real directory and executed as ONE writable multi-repository task (§9, `workspace-model.md` §1/§3).

Everything else that the word "virtual tree" might suggest is out of scope.

## 2. Invariants (verify before touching any of these)

- A `vct:///` point is RESOLVED at task admission (`RuntimeOpts.admit_task_path/2`, whose second argument is the optional task type, defaulting to `nil`): a project or reserved link point becomes that project's absolute OS path and runs an ordinary task there, a workspace point is admitted as a **workspace run** (§9.3), and only a point that names nothing is refused (`{:error, :vct_link_unresolvable}`, §9.3).
- An **ordinary** task runs in one concrete repo worktree; `opts[:path]` is still the primary repo and the worktree/branch layout is untouched.
  A workspace run is the multi-repository case: its root agent works in its OWN git worktree of the VCT root repository — cwd `<worktree>/workspaces/<slug>`, whose member entries are directory symlinks — beside one ordinary worktree and one branch per reached member, so member code is never checked out in the workspace directory itself (§9.3).
- **Foreign repositories are gone**: there is no `%EvoGit.Core.ForeignRepo{}`, no `EvoGit.AgentScheduler.ForeignWorktree` and no `:foreign_repos` task opt; a workspace's ordered members are the one extra-roots mechanism, and a `genesis.toml` `[foreign_repos]` section is read and IGNORED with ONE warning per config path (`workspace-model.md` §4).
- **In-repo references stay relative**: a node is still `"./src/auth"`, byte-identical to before; no `vct:///` URL is ever written where a node path is expected.
- **The link list stays project-only**: the reserved system link `vct:///genesis-source` never appears in `projects/1` / `search/2`, and a workspace point appears there only with `:include_workspaces`; the dashboard's project palette reads workspaces through `workspace_entries/1,2` instead (§9.5).
- The ONLY extra-root prompt block is `# Workspace` (`EvoGit.Agent.WorkspacePrompt`), rendered for a workspace run alone; the retired `# Linked Projects` table and `# Virtual Context Tree` section no longer render anywhere.
- **The link table is authoritative metadata**: materialization is a derived, best-effort mirror of it, and no reader trusts the tree for membership, kind or target.
- The global context stage still uses the fixed label `global/CONTEXT.md`; no `vct:///` URL and no OS path is rendered as a CONTEXT.md file path in a prompt.
- Legacy SQLite `projects` rows are moved into the link table by migration `…000007_vct_mounts` (whose file name is frozen history), which then drops `projects`; a fresh database never creates it.

## 3. URL format — `EvoGit.VCT.Path`

Canonical forms:

```
vct:///                     # the VCT root
vct:///projects             # the projects folder
vct:///projects/foo         # a project link point
vct:///projects/foo/bar     # a nested node under a point
vct:///workspaces           # the workspaces folder
vct:///workspaces/foo       # a WORKSPACE point (§9)
vct:///genesis-source       # a reserved SYSTEM point (§8)
```

Only **local** addressing is supported today: the authority must be empty.
`vct://host/projects/foo` is rejected with `{:error, :non_local_authority}`, and that reserved error (not a different scheme) is what leaves the door open for a future `vct://<host>/<path>` remote form.

Parsing/normalization rules (`parse/1`; `parse!/1` raises `ArgumentError`):

- the input must begin with the literal `vct://` scheme (`{:error, :invalid_scheme}` otherwise);
- after the scheme, a `vct://` with no path is `{:error, :invalid_path}`; a remainder that does not start with `/` is a host authority (`{:error, :non_local_authority}`);
- duplicate and trailing slashes are collapsed (`vct:////projects//foo/` → `vct:///projects/foo`);
- a segment is rejected when it is empty, `"."`, `".."`, contains `/`, or contains control characters (`\x00`–`\x1F`, `\x7F`) — reported as `{:error, {:invalid_segment, segment}}`;
- non-binary input is `{:error, :invalid_path}`.

`format/1` always emits the canonical form: one slash between segments and no trailing slash except the root (`vct:///`).
The canonical round-trip holds: `parse(format(p)) == {:ok, p}` for every successfully parsed URL, and formatting is stable under repeated parse/format.
`join/2`, `segments/1`, `last_segment/1`, `ancestor?/2` (strict segment prefix), `under?/2` (prefix incl. equality) and `relative_to/2` operate on segments only — never on a filesystem.
A `String.Chars` implementation renders the canonical URL.

**A point's physical path is the VCT root joined with the point's segments**, so the `vct:///` path IS the relative path inside `<data_dir>/vct/`; that rule, its worked example and the materialization contract are in `vct-links.md` §3–§5.
A segment set is already validated by `parse/1`, so materialization can never escape the root.
Only points are materialized: a path below a point resolves through its link, and a link point may name an OS path that does not exist (portability across machines, restore, or a repo on a detached volume), in which case the symlink dangles and resolution still works from the table.

## 4. Storage — task store + `<data_dir>/vct/`

`<data_dir>` is `EvoGit.Platform.data_dir/0`, so a `[data] dir` config override relocates the task DB and the VCT tree coherently with the logs.

The **link registry is relational state in the task store** (`<data_dir>/tasks.sqlite`), not a file; `<data_dir>/vct/` is the materialized root and the home of the global context:

```
<data_dir>/tasks.sqlite              # task store: the vct_links table lives here
<data_dir>/vct/                      # ALWAYS a git repository, created at boot
  CONTEXT.md                         # optional GLOBAL context (committed when present)
  .gitignore                         # created at boot when absent, else extended with missing entries
  projects/genesis -> /home/me/Source/genesis          # a linked project (ignored)
  genesis-source     -> /home/me/Source/genesis        # a reserved system link (ignored)
  workspaces/foobar/                 # a real directory; only its context file is tracked
    CONTEXT.md                       # the workspace's own context (committed)
    genesis -> /home/me/Source/genesis                 # a member symlink (ignored)
  .genesis/workers/worker_T<n>_A<m>/ # a workspace agent's worktree of this root (ignored, created on demand)
    workspaces/foobar/               # that agent's cwd: the member symlinks plus a tracked CONTEXT.md
```

A workspace agent's worktree is an ordinary git worktree of the VCT root repository, so its `workspaces/<slug>` directory holds one directory symlink per reached member (each pointing at that member's own worktree) plus the workspace's own `CONTEXT.md` as a regular file committed on that agent's branch.

### 4.1 The link table — `vct_links`

`vct_links` is the table created as `vct_mounts` by migration `…000007_vct_mounts`, widened additively by `…000011_vct_workspace_mounts` (§9.4) and renamed in place by migration 12; columns and semantics are unchanged by the rename:

| column | type | notes |
|---|---|---|
| `point` | TEXT PRIMARY KEY | canonical `vct:///projects/<name>` point, a workspace point `vct:///workspaces/<name>`, or a reserved system point such as `vct:///genesis-source`; unique within the table |
| `path` | TEXT UNIQUE, NULLABLE | absolute OS path the point binds to; NULL for a workspace point, which owns no OS path of its own |
| `name` | TEXT NOT NULL | display name |
| `kind` | TEXT NOT NULL | link kind, `"git"` or `"workspace"` |
| `last_opened_at` | TEXT | ISO-8601, or NULL for a point never opened |
| `members` | TEXT | NULLABLE JSON ARRAY of member maps, in order; a workspace's ordered member list, empty for a git point |
| `description` | TEXT | NULLABLE free-text description (workspaces; optional for any kind) |

- `EvoGit.Store.list_vct_links/1` returns STRING-KEYED entries newest first (`last_opened_at` DESC, `nil` LAST, `point` ASC tie-break); a failed read degrades to `[]` through the store's fault-isolated read path.
- `EvoGit.Store.save_vct_links/2` is an **atomic replace-all** inside one transaction, so a reader sees either the old table or the new one.
- `EvoGit.VCT` keeps the authoritative list in memory as a read cache and writes the whole table back before its state changes, so memory and database can never disagree.
- `last_opened_at` uses the store's shared ISO-8601 TEXT wire format (`EvoGit.Store.Types.TaskTimestamp`).
- The one table holds **both** user project links and reserved system links (§8); the two differ only in their point namespace and in the rules applied to them, never in storage or in the write path.
- There is no JSON link table and no boot-time import.

### 4.2 The global context and the root repository

`<data_dir>/vct/CONTEXT.md` is the **global context level**, read by `global_context/0` (`""` when absent or unreadable) and written verbatim by `put_global_context/1`.

The root repository exists from boot — the VCT child creates it (idempotent, an existing `.git` is reused) together with the boot `.gitignore` (`EvoGit.VCT.Root.ensure_gitignore/1` creates it when absent and otherwise appends only the MISSING entries, preserving every existing line) — so a context write never has to initialize git:

- non-blank content is staged and committed as `Update global context`; a clean tree commits nothing;
- the `.gitignore` excludes `projects/`, `genesis-source` and `workspaces/*/*`, re-including `workspaces/*/CONTEXT.md`, so the tree stays context-only and portable;
- `.genesis/` is APPENDED as its own line by `EvoGit.AgentScheduler.WorkspaceWorktree.ensure/5` the first time a workspace worktree is needed, preserving every existing line byte-for-byte, so workspace worktrees never appear as committed content;
- git failures are logged and never lose the written file;
- blank content is written verbatim and commits nothing.

Which paths are tracked and which are never tracked is contract, and it lives in `vct-links.md` §4.

## 5. Spatial dimension — `%EvoGit.Core.ContextNode{}`

The node struct separates **identity** from **presentation**:

| Field | Meaning |
|---|---|
| `path` | in-repo relative `"./…"` string; byte-identical to before; the ONLY field used to expand files |
| `repo` | the concrete repo root (absolute OS path); unchanged |
| `repo_id` | which repository this node belongs to (`"primary"` by default); unchanged |
| `vct_path` | canonical VCT URL (`vct:///projects/foo/src/auth`) or `nil`; INTERNAL metadata |

`load/2,3` populates `vct_path` via `EvoGit.VCT.vct_path_for(repo_path, normalized_path)`, which finds the link containing `repo_path` (longest OS-path prefix, path-boundary aware) and joins the relative segments.
The read is **total**: a missing/dead VCT server, an unlinked repository, an absolute/`..`-bearing relative path or a non-binary input all yield `nil`.
`vct_path` is never used to expand a file, never derived from `path` and never rendered in a prompt.

**Routing to a deeper node still works exactly as before**: `hierarchy_nodes/2,3` remains purely syntactic (it builds the `"./"; "./foo"; "./foo/bar"` chain and never touches the filesystem), `build_context/2` filters by `File.dir?/1`, and the agent loop still addresses nodes by their relative `path`.

## 6. Context-tree generation

`EvoGit.Core.ContextNode.build_context/2` is still the only function that turns the context tree into prompt text.
Its output is: the **global level first** (when the VCT global context is non-empty), then the in-repo directory chain, then the unchanged location block.

- The global stage is read from `EvoGit.VCT.global_context()` and is always labelled with the literal `File: global/CONTEXT.md` — **never `/`** and never an OS path or the `vct:///` URL of the file.
- Every stage whose `CONTEXT.md` is absent or blank **after front-matter stripping** is skipped, so no empty fenced code block is ever rendered.
- If nothing renders (no global context and no non-blank in-repo stage), only the location block is emitted — `build_context/2` still returns `{:ok, location_info}`.
- A workspace run renders the workspace's own tracked `CONTEXT.md` first, then the in-repo chain of every member its node path reaches, each read from that member's worktree; a member's chain is never duplicated per repository.
- The workspace stage is read from the AGENT's workspace directory (`<vct_worktree>/workspaces/<slug>`, where its tracked `CONTEXT.md` lives), falling back to the workspace's physical directory for the READ-ONLY repo-less session that provisions no worktree.
- The rest of the `<context>` block is unchanged: authority paragraph, repo notes, quality guidance, background-job snapshot and clock are all injected by `EvoGit.Agent.ContextBuilder` as before, and a workspace run adds the ONE `# Workspace` section (§9.3) in the single extra-root slot.
- The location block gains ONE line for an ordinary task on a link point — `VCT point: '<point>'. This task runs in that point's project repository, not inside the VCT tree.` — while a workspace run renders `Current Workspace: '<point>'`, `Current Assigned Node: '<node_path>'` and `Current Workspace Directory: '<dir>'` in place of the worktree claim: that directory is a git worktree of the VCT root repository, its `./CONTEXT.md` is tracked by it, and `./<member-id>` is a symlink to that member's worktree.
- The message-#1 byte-identity / refresh contract is unchanged: dynamic context is assembled into the first user message, compression refreshes append a runtime-context message rather than rewriting `[system, first_user]`.

The VCT therefore changes **what can appear at the top of the tree** and **what location a task may run in**, not how context is assembled or refreshed.

## 7. The VCT project registry

The project registry is a **persistent, capped registry of project links**; the dashboard's project list is the workspace roster built on it (§9.5).

- Opening or creating a project links it (`EvoGit.VCT.link/2`), which refreshes `last_opened_at` and materializes the point; linking an already-linked normalized OS path is idempotent and keeps the existing point.
- Registration derives a stable, deduplicated `vct:///projects/<basename>` point (a basename collision gets `-N`), updates the name only for a non-blank name, and **re-points** a same-named point whose recorded OS path is gone instead of accumulating a second point. A new path is never required to exist.
- The registry is **capped**: `EvoGit.VCT.max_projects/0` is 100 by default (app env seam `:vct_max_projects`); linking beyond the cap evicts the oldest points (`nil` `last_opened_at` counts as oldest, deterministic tie-break), so the table stays bounded and newest-first.
- `%EvoGit.VCT.Link{point, path, name, kind, last_opened_at, members, description}` is the single link struct (a project link carries `members: []` and a `nil` `description`); `EvoGit.TaskRegistry` carries no project API, and the only project topic is `"vct"`.
- PubSub: every successful link mutation publishes exactly one node-aware `{:vct_updated, node()}` on `"vct"`; a successful `put_global_context/1` publishes the same message, and broadcasts are best-effort.
- Cross-node access: `EvoGit.AgentScheduler.RemoteAPI.projects/0 | link_project/2 | forget_project/1`, mirrored by `EvoGit.RemoteNode.projects/1 | link_project/3 | forget_project/2` and `EvoDash.NodeContext.projects/1 | link_project/3 | forget_project/2`.
- Agent command: `ListProjects.list_projects` (`EvoGit.Agent.Tools.ListProjects`) lists this node's project links newest-first.

The registry is **project-only where it is visible**: `projects/1` and `search/2` exclude reserved system links (§8) and workspace points (§9), so the cap and the `ListProjects` agent command never see them; `:include_workspaces` opts a caller into the workspaces. Both namespaces stay resolvable by POINT through `resolve/1`, but only a reserved link is an OS-path owner: `link_for_path/1` and `vct_path_for/2` answer for the paths underneath it, while a workspace link carries no path and is therefore never a path prefix — an OS path belongs to a workspace's MEMBERS and is answered by `workspace_for_path/1` (and `workspaces_for/1`).

**Dashboard.** The Projects palette lists the persisted WORKSPACES newest-first — one row per workspace, labelled by the workspace's editable `name` — because a workspace groups one or more projects (§9).
Opening a row selects its workspace point, opening or creating a repository resolves (or creates) the workspace that owns it, "Forget project" deletes the workspace link, and the palette reloads on `{:vct_updated, node}`.
Ordering is by workspace recency only.

## 8. Reserved system links — the first one: `vct:///genesis-source`

A **system link** is a point Genesis owns for its own operation rather than one the user opens.
The first (and, today, only) one is `vct:///genesis-source`, the VCT identity of Genesis's own source checkout.

### 8.1 The reserved-point rule

- Project links live under `vct:///projects/…`; **every point outside that subtree is reserved** for a system link and is a fixed literal, never derived from a user path.
- Reserved links live in the **same `vct_links` table** and the same `%EvoGit.VCT.Link{}` struct, with the same atomic replace-all write and the same node-aware `"vct"` broadcast — there is no second registry, no separate file and no new transport.
- They **are** resolvable like any link: `resolve/1`, `link_for_path/1` and `vct_path_for/2` see them, which is what gives a node inside the source tree a `vct_path` (the repo-less assistant's context node carries `vct:///genesis-source`).
- They **are materialized** at `<data_dir>/vct/genesis-source` as a symlink to the source checkout; the symlink is the only filesystem effect, and it is never committed.
- They are **excluded** from `projects/1` and `search/2`, so the dashboard project palette, project auto-activation and `ListProjects` keep listing user projects only.
- They are **never evicted**: the `max_projects/0` cap applies to project links only.
- `forget/1` **refuses** them with `{:error, :reserved_point}`.

### 8.2 Registration and the source-root chain

- The source Genesis reads is decided by ONE mode, `EvoGit.SelfReflectiveSource.source_mode/0`: **`:source`** when the instance runs from a checkout it was built from (`mix run`, `iex -S mix`, `mix phx.server`) and **`:release`** for a built release — always `:release` under the compile-time `:test` env, so the suite stays hermetic.
  `:source` is detected by walking up from `Application.app_dir(:evo_git)` to the first ancestor holding `mix.exs` + `VERSION` + `apps/evo_git/mix.exs` (`source_root_from_app_dir/1` / `running_source_dir/0`); a release app dir has no such ancestor.
  The `:self_reflective_source_mode` app env is the explicit mode seam, and `source_dir/0` is the ONE accessor both modes go through: the `:self_reflective_source_dir` app env outright, else the running checkout in `:source` mode (falling back to `managed_dir/0` when it cannot be located), else `managed_dir/0`.
- `vct:///genesis-source` binds to that `source_dir/0`, which `EvoGit.SelfReflectiveSource` owns: the **running checkout** in `:source` mode, the **managed shallow clone** `<data_dir>/genesis-source` (`managed_dir/0`) in `:release` mode.
  A dev run therefore needs no download at all — its reference is the tree it was built from — while the state-dir clone is the release-mode reference.
- The point is **seeded at boot** from `EvoGit.SelfReflectiveSource.system_links/0` through an `EvoGit.VCT` start option and **re-ensured after a successful clone or update** via `EvoGit.VCT.ensure_link/3`. Seeding does not clone, and a not-yet-provisioned checkout is a link pointing at an absent path whose symlink dangles.
- `clone/0` and `update/0` are the **release-mode** provisioning and refresh actions; in `:source` mode both answer `{:error, :running_from_source}`, because the state-dir clone is neither what a dev instance reads nor something it should create.
  `clone_at/2` stays the unguarded approved-path primitive behind the `genesis_source` tool's `prepare` action.
- A **release self-heals its clone at boot**: once the supervision tree (including the VCT child) is up and outside the `:test` env, `maybe_sync_on_boot/0` runs ONE unlinked, rescue/catch-wrapped process that calls `sync_now/0` when `sync_needed?/0` holds — `:release` mode, the `:self_reflective_source_auto_sync` app env (default `true`), a git-repo `source_dir/0`, and a `VERSION` that differs from the running `:evo_git` application version (`running_version/0`; an unreadable or nil version counts as a mismatch).
  The pull is shallow (`fetch --depth 1` + `reset --hard origin/<default-branch>`), and a `<source_dir>.auto-sync-version` stamp written BESIDE the clone only on success keeps a synced release from re-fetching on every restart while a failed or offline attempt retries on the next boot.
- **Point-addressed registration is idempotent**: the same OS path is a no-op (no write, no broadcast, no `last_opened_at` churn), a different OS path **re-points** the same point (and re-materializes the symlink), and the same OS path already linked elsewhere is **moved** to the reserved point rather than duplicated.
- **Rule 1 — the boot merge never steals a project's path**: the `:system_links` merge skips an entry whose OS path is already owned by a project link (logged at info, not a warning, since it is expected host state), leaving both the project row and the entry's own point binding exactly as they were; a reserved→reserved move is still performed.
  This is the ONE no-steal guard; the point-first `EvoGit.VCT.ensure_link/3` path (used after a sync) keeps its documented point-wins semantics.
- **Rule 2 — opening a reserved path makes it a project**: when a user opens the OS path a reserved link holds (e.g. the dev checkout behind `vct:///genesis-source`), `EvoGit.VCT.Table.register/4` re-points that RESERVED row onto a fresh unique `vct:///projects/<basename>[-N]` point so the project becomes listable in `projects/1`; a non-reserved point never churns under a stable path.
- Re-pointing `vct:///genesis-source` at another local checkout is therefore the supported way to make the self-reflective agent read a different source tree. The source-root chain (`reference_path/0`, the single source of truth) is: `:self_reflective_source_root` app env → `GENESIS_SOURCE_ROOT` → in `:source` mode with the `:self_reflective_source_dir` seam unset, the RUNNING checkout when it is a valid Genesis checkout (it precedes the VCT step, so a stale link left by an earlier release run cannot win) → the VCT link at `vct:///genesis-source` when it is a valid Genesis checkout (skipped entirely while that seam is set) → the valid `source_dir/0` → `nil`.
  A checkout qualifies when `.git` is a directory OR a regular gitfile (a git worktree or submodule), and a root `CONTEXT.md` exists.
- `EvoGit.SelfReflectiveSource.status/0` reports `point`, `linked`, `source_mode`, `running_version` and `managed_dir` alongside the checkout fields, and the dashboard System page's **Source** card shows the link point (a VCT row) next to the checkout directory.

### 8.3 What changes and what explicitly does not

Changes: the source tree has a VCT identity that resolves through the ordinary link API (`resolve/1`, `link_for_path/1`, `vct_path_for/2`), has a symlink at its physical path, and appears on the System page's Source card.

Does **not** change:

- **No clone, no checkout mutation, no second copy.** Materialization creates one symlink; the checkout directory stays an ordinary directory at its usual path.
- **No new transport or protocol**: the link rides the existing `vct_links` table, the existing API and the existing `"vct"` topic.
- **The project list/palette is untouched by the reserved point**: no reserved point appears in `projects/1`, `search/2`, the dashboard's project list or `ListProjects`.
- **Ordinary task execution is untouched**: `reflect` tasks are repo-less and have no worktree; every other repository task still runs in one concrete repo worktree, and a workspace run is a separate admission (§9.3) rather than a change to that one.
- **Nothing becomes user-editable in the VCT**: the link exposes a location, not an editor; the source gate, clone/update actions and configuration stay where they are.

## 9. Workspaces — the grouping unit, and how it runs

A **workspace** groups one or more projects (git repositories): one `slug` at `vct:///workspaces/<slug>`, stable at creation and repairable via `change_workspace_slug/2`, one editable display `name` (defaulting at creation to the first member repository's directory basename; renaming never moves the point), an optional `description`, and an ORDERED member list of at least one real git repository (§9.1).
It owns no bytes of its own: `vct_links.path` is NULL for it, its members own the paths, and creation requires at least one member.
It IS materialized — as a real, git-tracked directory holding one symlink per resolved member (§9.4) — and it IS the unit of execution: a task started on it runs as a writable, multi-repository **workspace run** (§9.3).
`docs/workspace-model.md` is the authoritative spec for this model; this section records what the VCT owns and what a workspace changed.

### 9.1 Members

A member is a real git repository, stored as a string-keyed map with four keys (all four are always written, absent values as `nil`):

| field | meaning |
|---|---|
| `id` | stable member id, derived from the repository directory basename, sanitized and deduped (`-2`, `-3` …) within one workspace; it names the member's symlink and its cwd-relative path `./<id>` |
| `role` | `"primary"` for the first member, `"member"` for every other one |
| `point` | an optional non-workspace `vct:///…` point the member names, typically `vct:///projects/<n>` |
| `path` | the member repository's absolute OS path |

The role is POSITIONAL: exactly one member — the FIRST in the ordered list — carries the stored role `"primary"`, and every other member is `"member"`.
Creation assigns it to index 0, inserting a member at position 0 promotes it and demotes the previous primary, reordering reassigns roles by position (moving a repository to the front makes it primary), and removing the primary promotes the first survivor.
`EvoGit.Core.Workspace.primary/1` — the stored primary, else the first member — is what task-level single-repository actions use (PR, extract skills, auto-resolve).
A workspace needs at least one member: creation without one is `{:error, :no_members}`, and removing the last remaining member is `{:error, :last_member}`.
Resolution is point-first: the stored `point` is looked up as a link, and the exact normalized OS `path` is looked up only when that point does not resolve.
A member whose ref no longer resolves is skipped and **reported** — `EvoGit.VCT.workspace_members/1` returns it under `:missing` — and is never silently dropped, never auto-created and never materialized.
Membership is metadata, not a filesystem probe, so naming an unlinked repository is legal until a point or path resolves.

### 9.2 Nesting — exactly one level

A member is a repository, never another workspace: creation and `add_workspace_member/3` reject a ref naming a workspace point with `{:error, {:member_is_workspace, point}}`.
Resolution additionally reports such a stored member as `:nested` and never expands it.
Nesting is therefore exactly one level deep, and cyclic workspaces are structurally impossible rather than merely forbidden.

### 9.3 Workspace execution — a VCT-root worktree, one worktree per member

A task may start on a workspace point, and it runs as a **workspace run**: the root agent sits one directory above every member repository and is responsible for all of them.
`EvoGit.TaskRegistry.RuntimeOpts.admit_workspace_point/2`, called from `admit_task_path/2` in `start_task`, sets `:path` to the workspace's resolved own path and carries `:workspace_point`, `:vct_point` and the string-keyed `:workspace` map (`"point"`, `"slug"`, `"name"`, `"description"`, `"path"`, `"members"` — each member `"id"`, `"role"`, `"name"`, `"path"`, `"point"`), and forces `persistent_state: false`.
It refuses a point that does not resolve and a workspace with zero resolved members with `{:error, :vct_link_unresolvable}`.
A GENESIS task on a workspace point is NOT a workspace run: it is admitted and executed in the workspace's PRIMARY member repository as an ordinary single-repository task, so its row stays persistent and pausable.
`EvoGit.Agent.Session.WorkspaceInstall.install/5` then provisions the run: ONE ordinary worktree per reached member inside that member's own repository (`<member_root>/.genesis/workers/worker_T<n>_A<m>`) on ONE branch name shared across that agent's members (`evogit-agent-T<n>-A<m>`), registered with the `WorktreeManager` as `keep_on_exit` deliverables, then the agent's OWN worktree of the VCT root repository (`<vct_root>/.genesis/workers/worker_T<n>_A<m>`, `EvoGit.AgentScheduler.WorkspaceWorktree.ensure/5`), registered separately with a nil branch so no teardown deletes the branch that carries the workspace `CONTEXT.md` commits.
That VCT worktree is created through the ordinary single-repository pipeline on the agent's task-scoped branch, after ensuring `.genesis/` is a line in the VCT root `.gitignore` and that the repository has at least one commit (ONE empty `vct: initialize workspace tree` commit when it has none).
The root agent's cwd is `<worktree>/workspaces/<slug>`: one directory symlink per reached member (named by member `id`, pointing at that member's own worktree) plus the workspace's own `CONTEXT.md` as a regular file tracked by the VCT repository, so every git command on member content runs in that member's worktree.
Members are writable at both the tool-dispatch layer and the sandbox layer (the sandbox dispatch's internal workspace grant, `workspace_spec_opts/0` in `EvoGit.Sandbox`): `write_roots` are the member worktrees plus the agent's workspace directory, `git_metadata_dir` lists every member's metadata dirs plus the VCT root's, and `workspace_write_paths` is the agent's workspace directory (the macOS genesis-scoped grant) — so a write through a member symlink lands in that agent's member worktree while every real repository working tree stays read-only, and the workspace context file stays reachable through the context tools.
The context chain reads the workspace's own `CONTEXT.md` from that same workspace directory, falling back to the workspace's physical directory for the read-only repo-less session (§6).
Completion commits each member worktree and reports `repos: %{member_id => %{commit_sha, branch_name, base_sha}}` beside the primary member's facts mirrored at the top level, plus `vct: %{point, commit_sha, branch_name}` for the workspace-context commit (`EvoGit.Runtime.Helpers.workspace_report/4`); review renders one card per member.
On a NORMAL session end `EvoGit.Agent.Session.terminate/3` calls `WorkspaceWorktree.destroy/2`, which removes only a strict descendant of `<vct_root>/.genesis/workers` and NEVER deletes the branch; a crash, kill or shutdown reclaims the worktree through the `WorktreeManager`, and `framework_root?/2` refuses the VCT root, its ancestors and any non-worker path under `.genesis`, so a failed run reclaims its worktree without ever touching the VCT repository.
A workspace run is NOT pausable (`{:error, :not_pausable}`) and not persistent, and it is not resumable in the dashboard.
`EvoGit.Runtime.VirtualNode`, the `:virtual_node` opt and read-only virtual-node execution are all gone: a workspace point is an executable target, not a described one.
The full model — member scope per agent, the context chain, write authority and the sandbox spec — is `workspace-model.md` §3.

### 9.4 Storage — a real directory of member symlinks

A workspace's physical path `<data_dir>/vct/workspaces/<slug>` is a REAL directory holding one symlink per RESOLVED member, named by member `id`, in stored order.
`:missing` and `:nested` members are skipped, their stale symlinks are pruned, and nothing here is ever deleted except a symlink the materializer owns.
The VCT root `.gitignore` ignores `workspaces/*/*` and re-includes `!workspaces/*/CONTEXT.md`, so the only tracked workspace content is its own context file; commits come from the global-context writer and from the runtime's completion-time context commit, never from the run's member worktrees.
`.genesis/` is appended as its own line by `WorkspaceWorktree.ensure/5` (§4.2), so the worktree machinery of a run is never tracked either.
Materialization writes the VCT ROOT working tree; an agent's context commit lands on that agent's branch in its OWN worktree of that root, never in the materialized directory.
Materialization stays additive and never destructive: membership, kind and target are always read from `vct_links`, never from the tree (`vct-links.md` §4–§5).

Migration `20260815000011_vct_workspace_mounts` rebuilds the link table with a NULLABLE `path` plus `members` (JSON array, order significant) and `description`, and preserves every existing git-point row byte-identically.
`…000007_vct_mounts` remains the create site and the legacy fan-out; the rebuild runs only against the old shape and is a no-op afterwards; migration 12 renames the table to `vct_links` without touching the shape.
Workspaces are **uncapped**: `max_projects/0` bounds project links only, so no cap, eviction or count ever touches a workspace.
A workspace is never an OS-path owner either — `link_for_path/1` ignores it (a link without a path can never be a path prefix), and one OS path still never belongs to two links.

**Boot backfill.** `EvoGit.VCT.Backfill`, called only from `VCT.init/1`, turns every `vct:///projects/<n>` link that no workspace already covers into the primary member of a single-member workspace: ONE identity — the repository directory basename, else the normalized link name, else the point's last segment — feeds BOTH the slug (through the sanitizer) and the display name, an occupied slug is DEDUPED to `<slug>-2`, `-3`, … instead of skipped, and the source link's `last_opened_at` is carried over.
The backfill is idempotent — a project already covered by any workspace member is never covered twice — and a failed persist reverts that workspace and retries on the next boot.
A repository linked while the node runs backfills at the NEXT boot.

### 9.5 API, RPC and entry points

Workspace management is a first-class core surface on `EvoGit.VCT`: `create_workspace/2,3,4` (slug-keyed idempotent upsert, in both the `(name, members[, opts])` and the `(name, description, members[, opts])` shapes, with `opts[:slug]` fixing the slug at creation), the membership edits `rename_workspace/2`, `set_workspace_description/2`, `add_workspace_member/3`, `remove_workspace_member/2`, `reorder_workspace_members/2` and `delete_workspace/1`, the reads `workspaces/1`, `workspace_members/1`, `workspace_entries/1,2`, `workspace_for_path/1`, `workspaces_for/1` and `workspace_point?/1`, and the one repair `change_workspace_slug/2`.
No mutation ever moves the point or its slug, and every membership edit re-materializes the workspace directory; `:include_workspaces` on `projects/1`/`search/2` stays `false` by default so existing callers are unchanged, and `forget/1` also accepts a workspace point or a bare workspace name.
The slug changes ONLY through `EvoGit.VCT.SlugRepair`, the single repair path behind `change_workspace_slug/2` and `mix vct.workspace set-slug`: it replaces the point alone (name, description, member ids/order/roles and `last_opened_at` verbatim), persists the row BEFORE repointing persisted task references, and treats the task rewrite as best effort.
The node-aware RPC twins are `EvoGit.AgentScheduler.RemoteAPI` (`workspaces/0`, `create_workspace/3,4`, `workspace_members/1`, `workspace_entries/0,1`, `workspaces_for/1`, `workspace_for_path/1`, `rename_workspace/2`, `set_workspace_description/2`, `add_workspace_member/3`, `remove_workspace_member/2`, `reorder_workspace_members/2`, `delete_workspace/1`), mirrored by `EvoGit.RemoteNode` (same names, node first) and by `EvoDash.NodeContext`.
The dashboard's projects surface lists workspaces only — one row per workspace, labelled by its `name` — and opening a repository resolves (or creates) the workspace that owns it through `workspace_for_path/1`; a repository link stays an implementation detail of membership.
Operators have the same operations from the CLI: `mix vct.workspace list|show|create|rename|set-slug|add-member|remove-member|reorder|delete`, idempotent like the API, for example

```
mix vct.workspace create genesis --member vct:///projects/genesis --description "…"
mix vct.workspace add-member genesis vct:///projects/genesis-doc
mix vct.workspace set-slug genesis core-runtime
```

### 9.6 The worked example

`mix vct.workspace create genesis --member vct:///projects/genesis` creates the workspace at `vct:///workspaces/genesis`, names it after that repository, makes it the stored `"primary"` member, and materializes `<data_dir>/vct/workspaces/genesis` as a real directory holding a `genesis` symlink to the repository — the materializer creates only the directory and its member symlinks, so the directory gains the workspace's own tracked `CONTEXT.md` once a workspace context write lands.
`mix vct.workspace add-member genesis vct:///projects/genesis-doc` appends a `"member"` with a fresh id and materializes a second symlink beside the first; the point, the slug and the primary role never change.
A task started on `vct:///workspaces/genesis` then runs above both repositories: one worktree per member, one branch per changed member, one commit per member recorded in the result's `repos` map, and one review card per member.
It is created through the same command (or `EvoGit.VCT.create_workspace/4`, or the RPC pair) — no special path exists behind it and no code seeds it.

## 10. API surface — `EvoGit.VCT`

The supervised GenServer owns I/O (the store-backed table, materialization, broadcasts, the root repository and the global context file); the pure rules live in `EvoGit.VCT.Table` so they can be tested without a process, a store or a data directory.

| Function | Contract |
|---|---|
| `link(path, opts \\ [])` | absolute OS path → `{:ok, %Link{}}` (`:name` sets the display name); idempotent per normalized OS path (refreshes `last_opened_at`, keeps the point); materializes the point best-effort; `{:error, :relative_path \| :invalid_path}` for bad input |
| `ensure_link(point, path, opts \\ [])` | point-addressed registration used for reserved system links: same point+path → `:ok` no-op (no write, no broadcast, no recency churn); same point, different path → re-points it; same normalized OS path linked at another point → moves it here |
| `projects(opts \\ [])` | **project** links newest-first (`last_opened_at` DESC, `nil` last), reserved system links excluded; `:limit` is a positive-integer cap, any other value ignored; `:include_workspaces` (default `false`) adds workspace points |
| `search(query, opts \\ [])` | case-insensitive substring over display name, OS path and point, reserved system links excluded; a blank query matches every project link, a non-binary query none; `:limit` and `:include_workspaces` as in `projects/1` |
| `forget(key)` | by VCT point (`"vct:…"` / `%Path{}`), OS path, or a bare workspace name → `:ok` (and removes the materialized entry); `{:error, :not_found}` when no link matches; `{:error, :invalid_point}` for a bad key; `{:error, :reserved_point}` for a reserved system link |
| `resolve/1` | point or exact OS path → `{:ok, link}` \| `{:error, :not_found}` |
| `link_for_path/1` | link containing an OS path (longest path-boundary prefix), or `nil` |
| `vct_path_for/2` | canonical URL for a relative path inside the link containing `repo_root`, or `nil` |
| `vct_paths_for/2` | one canonical URL per input path in a SINGLE call, in input order; `nil` for an unlinked repo or an escaping path, and never a shortened list |
| `root_dir/0` | `<data_dir>/vct` of the running instance — the root of the materialized tree and its git repository |
| `physical_path/1` | the point's path inside the VCT root, computed purely so it never requires the path to exist; `{:error, :invalid_point \| :vct_unavailable}` |
| `link_target/1` | the OS path a project or reserved link binds to; `{:error, :not_a_link}` for a workspace point, `:not_found` for an absent row |
| `reconcile/0` | the ONE idempotent whole-tree sync with the link table; best effort and `:ok` even on a host that cannot create symlinks |
| `max_projects/0` | the cap: 100 by default, app env `:vct_max_projects` (a non-positive or non-integer value falls back to the default) |
| `global_context_path/0` | `<data_dir>/vct/CONTEXT.md` (computed default even with no server) |
| `global_context/0` | file contents, `""` when absent or unreadable |
| `put_global_context/1` | write verbatim, then commit when the content changed (the root repository exists from boot) |
| `create_workspace(name, members, opts \\ [])` | slug-keyed idempotent create-or-upsert at `vct:///workspaces/<slug>`, in both the `(name, members[, opts])` and the `(name, description, members[, opts])` shapes, with an ORDERED member list and `opts[:slug]` fixing the slug at creation; `{:error, :no_members}`, `{:error, {:member_is_workspace, point}}`, `{:error, {:invalid_member, ref}}`, `{:error, :invalid_members}`, `{:error, :invalid_name}`, `{:error, :invalid_slug}` |
| `rename_workspace(key, name)` | display name ONLY (point, slug, members and `last_opened_at` untouched); `{:ok, entry}` or `{:error, :not_found \| :not_a_workspace \| :invalid_point \| :invalid_name}` |
| `set_workspace_description(key, description)` | sets (blank → `nil`) the description only; `{:ok, entry}` or an error |
| `change_workspace_slug(key, slug)` | the ONE slug repair (`EvoGit.VCT.SlugRepair`), keyed by workspace point, bare name or `%Path{}`: replaces the point alone, preserving `name`, `description`, members (ids, order, positional primary role) and `last_opened_at`; persists the row, removes the old materialized directory, materializes the new one and then repoints persisted task references best effort; a same-slug request is a no-op; `{:error, :not_found \| :not_a_workspace \| :reserved_point \| :invalid_slug \| :slug_taken}` |
| `add_workspace_member(key, ref, opts \\ [])` | appends ONE member (or inserts at `opts[:position]`) with a fresh id; a repository already present — the same non-nil point, the same normalized absolute path, or a point resolving to another member's path (identity, not point+path equality) — is `{:error, :member_exists}` |
| `remove_workspace_member(key, member_id_or_ref)` | removes a member by id, point, path or ref map, promoting the first survivor when the primary goes; `{:error, :member_not_found \| :last_member}` |
| `reorder_workspace_members(key, member_ids)` | `member_ids` must be an exact permutation of the current ids (order only, roles kept); `{:error, :invalid_member_order}` |
| `delete_workspace(key)` | removes the workspace row, its member symlinks and its own `CONTEXT.md`, then the now-empty directory; members and their links stay untouched |
| `workspaces(opts \\ [])` | **workspace** points newest-first; `:limit` as in `projects/1`; uncapped |
| `workspace_members(point_or_name)` | `{:ok, %{workspace:, members:, missing:, nested:}}` for a workspace point or bare name; `{:error, :not_found \| :not_a_workspace \| :invalid_point}` |
| `workspace_entries/1` | EVERY workspace with its members already resolved, in ONE call (never loop `workspace_members/1` per workspace); a dead server degrades to `[]` |
| `workspace_entries/2` | ONE workspace with FLAT member entries (`:id`, `:role`, `:point`, `:name`, `:path`), stored order, `:missing`/`:nested` unexpanded |
| `workspace_for_path(path_or_point)` | the workspace whose member covers an absolute OS path, member point or its own point (longest member path wins); `{:error, :not_found}` |
| `workspaces_for(project)` | the workspaces whose members cover a project point, bare project name or absolute OS path, newest first (`[]` when none) |
| `workspace_point?(term)` | total, process-free predicate for `vct:///workspaces/…`; the workspace-run gate |

`EvoGit.VCT.Table` keeps the pure rules, including `project_links/1` for the visible project list.

Task admission sits outside this surface: `EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/2` rewrites a `vct:///` point into the OS path the task runs in — a workspace point into the workspace's physical directory plus `:workspace_point`, `:vct_point` and the string-keyed `:workspace` facts (with `persistent_state` forced `false`, §9.3), a project or reserved link point into its link target plus `:vct_point` — and refuses an unresolvable point with `{:error, :vct_link_unresolvable}` (§9.3).

Materialization is an internal seam rather than part of this API surface: a point's physical path is `<data_dir>/vct/` joined with the point's segments, and it is reconciled best-effort on every link mutation and at boot (`vct-links.md` §3–§5). No caller depends on the tree existing; every reader goes through the table.

**Reads are total, mutations degrade.** Every client call resolves a missing/dead server to its documented empty value (`[]`, `nil`, `""`, `{:error, :not_found}`); mutations return `{:error, :vct_unavailable}`. A VCT fault can never crash a caller (for example a boot race from `ContextNode`), and broadcasts are best-effort.
Materialization is inside that rule: it can fail without failing the mutation.

**Isolation seam.** `server/0` is read at call time from the `:evogit_vct_server` process-dictionary key (set by `init/1` for self-calls), falling back to the registered singleton `EvoGit.VCT`.
`start_link/1` accepts `:name`, `:data_dir` (default `EvoGit.Platform.data_dir/0`), `:store` (default `EvoGit.Store`) and `:system_links` (reserved links to seed at boot, default `[]`, fed from `EvoGit.SelfReflectiveSource.system_links/0`).
Tests start isolated instances with a unique name, data dir and store (an isolated `EvoGit.Store` owning its own database), so the app-global table is never touched.

## 11. Migration and test strategy

- **One migration owns the table.** `…000007_vct_mounts` is the only create site. On a legacy database it moves the `projects` rows into the link table (VCT-identical point derivation from the basename with `-N` dedupe, preserved display names, newest-first, non-absolute rows skipped with a `Logger.warning`, inserts `INSERT OR IGNORE`) and then drops `projects`. A fresh database never creates `projects` at all (`…000001` deliberately omits it), so the legacy section is an O(1) no-op there.
- The fan-out is capped to the 100 NEWEST rows, so a migration can never produce a table the VCT itself would refuse to grow.
- The migration is self-contained Elixir (the point rules are inlined so an applied migration stays frozen history), runs its statements in body order and asserts post-conditions: the exact table shape and the absence of `projects`.
- **The workspace columns come from a separate, guarded rebuild.** `…000011_vct_workspace_mounts` rebuilds the table (SQLite cannot drop `NOT NULL` in place) only while the old shape is present, copies every existing row's five legacy columns verbatim and leaves `members`/`description` NULL; a re-run asserts the current seven-column shape and is otherwise a no-op, and a missing table is an `Ecto.MigrationError` rather than a silently empty registry. Migration version 10 is retired and must not be reused.
- **Migration 12 is a pure rename** of the table to `vct_links`: same seven columns, same indexes, same rows, no data copy. It is the only place the old table name survives, alongside the frozen file names `…000007_vct_mounts` and `…000011_vct_workspace_mounts`, which never change.
- **Migration 13 (`…000013_task_workspace_linkage`) adds an ANNOTATION only**: a probe-guarded nullable `tasks.linked_workspace_point` column plus its non-unique index, with no backfill and no execution change — it is not a `TaskInfo` field and not in `Store.Codec.task_columns/0`. `EvoGit.VCT.TaskLinkage.link_all_safe/2` fills it at boot from `VCT.init/1` in ONE `EvoGit.Store.link_tasks_to_workspaces/2` call that skips an already workspace-scoped task, so re-running is idempotent.
- The VCT child starts **after** `EvoGit.Store` (its table lives there) and **before** `EvoGit.TaskRegistry` (so every later reader finds a ready list); at start it ensures the root repository and reconciles materialization.
- Tests are `async: true` and touch only pure modules or isolated instances:
  - `vct/path_test.exs` — parsing, normalization, rejection of non-local authorities / dot / control segments, and the parse/format round-trip, including that no accepted point can escape the VCT root when joined.
  - `vct/link_test.exs`, `vct/table_workspace_test.exs` and `vct/workspace_api_test.exs` — the pure member/link rules and the workspace mutations: member normalization and validation, `{:member_is_workspace, point}`, one-level nesting, `:missing`/`:nested` resolution, slug immutability across a rename, the primary-role rules (create, add, reorder, remove), `:no_members` / `:last_member` / `:member_exists` / `:invalid_member_order`, `project_links/1` and the workspace namespace predicates.
  - `vct/backfill_test.exs` — the boot backfill: one single-member workspace per uncovered project link, the one identity feeding both slug and name, the `-N` slug dedupe, idempotence, and a failed persist reverting.
  - `task_registry/vct_path_admission_test.exs` — `admit_task_path/2`: a workspace point admitted as a workspace run (`:path` = the workspace directory, `:workspace` facts, `persistent_state` forced off), a point resolving to a project admitted as an ordinary task in that project's repository, `:vct_link_unresolvable` for an absent row, an unparseable `"vct:garbage"` or a sub-path, and ordinary paths admitted unchanged.
  - `store/vct_workspace_mounts_migration_test.exs` — the guarded rebuild: legacy rows preserved, new columns NULL, the current shape asserted, and the no-op re-run.
  - `store/vct_links_migration_test.exs` — the legacy→link-table move + drop + cap, the fresh-database path with no `projects` table, and the rename migration applied twice against both shapes.
  - `vct_test.exs` — link idempotency and dedup, portability re-pointing, resolution, newest-first ordering, search, the cap/oldest-eviction rule, reserved system links (boot seeding, point-addressed no-op / re-point / move, exclusion from `projects/1` and `search/2`, exemption from the cap, `{:error, :reserved_point}` on forget), broadcasts, global-context git initialization, degradation with an unavailable store or dead server, and durability across a server restart.
  - Materialization behaviour: idempotent create, a re-point replacing a stale symlink, a real file at a physical path never deleted, a workspace directory holding one member symlink per resolved member in stored order, a member removed from a workspace losing its symlink, a `:missing`/`:nested` ref getting none, and degraded mode on a host without symlinks leaving the table authoritative.
  - Workspace-run behaviour (`runtime/workspace_e2e_test.exs`, `agent/session/workspace_setup_test.exs`, `agent_scheduler/workspace_worktree_test.exs`, `sandbox/workspace_spec_test.exs`): one worktree and one branch per reached member PLUS the agent's own VCT-root worktree, whose `workspaces/<slug>` directory holds one member symlink per reached member and a tracked `CONTEXT.md`; the report's `repos` map and `vct: %{point, commit_sha, branch_name}`; a sandbox grant whose write roots are the member worktrees plus the workspace directory with the member and VCT git metadata writable; `{:error, :not_pausable}` on a pause; and the VCT worktree destroyed on a normal end while its branch survives.
  - `vct/task_linkage_test.exs` — the boot task→workspace annotation: one pair per covered project task, the dedupe/first-workspace rule, the already-workspace-scoped skip, and idempotence.
  - `vct/slug_repair_test.exs` — the slug repair: point-only replacement with name/description/member order+roles and `last_opened_at` preserved, the same-slug no-op, `:slug_taken` / `:invalid_slug` / `:not_a_workspace` / `:reserved_point`, the old directory removed and the new one materialized, and the best-effort task repoint after the persist.
  - `store/operations/vct_links_test.exs` — newest-first ordering, string-keyed entries with a loaded `DateTime`, the atomic replace-all write (including a rolled-back failure) and disk-full mapping.
- **Equivalence expectation**: with an empty global context and an unlinked repo, every rendered context chain, node `path`, `repo_id`, worktree path and prompt is byte-identical to before the VCT, apart from the ONE `VCT point: '<point>'` line the location block gains for a link-point task.

## 12. Planned next steps

The following are design intent, **not implemented**:

- **`vct://<host>/<path>` — remote/cross-node links.** The URL format reserves the authority segment, and `Path.parse/1` already returns `:non_local_authority`; no transport or resolution exists.
- **Global-context UI.** There is no dashboard editor for `<data_dir>/vct/CONTEXT.md` or for a workspace's own `CONTEXT.md` yet; they are written through the API and the context tools only.
- **Capability links as future links of git repos** — skills, memory and MCP servers expressed as ordinary git repos linked at a point, so no new backend is needed per kind. `vct:///genesis-source` (§8) is the **first system link** and the proof of the reserved-point mechanism, but it is the only one built.
- **Nested / submodule links.** The link model has no `parent`/`path_in_parent` yet; submodules remain indistinguishable from an unrelated repo at an absolute path.
- **Materialization hardening.** Materialization is now real, so the concerns the earlier design used to defer are live risks rather than hypotheticals: a link target that changes (or disappears) under a running workspace run is not detected mid-run, a symlink is only as safe as the process that creates it, and degraded materialization has no operator-facing surface.

Open questions:

1. Should the global context be one per machine (today's single `<data_dir>/vct/CONTEXT.md`) or per workspace/project?
2. When remote links arrive, is the authority a host identity or a named connection, and how does a link point stay stable across hosts?
3. Should `kind` grow beyond `"git"`/`"workspace"` in the in-memory model before any other kind exists, or only when the first one is built?
4. Should `forget/1` become `unlink/1` so the API matches the link vocabulary?
5. Should a workspace run's VCT branch be reclaimed after review/merge — today it is never deleted, so the branches carrying workspace `CONTEXT.md` commits accumulate?
