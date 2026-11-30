# The Virtual Context Tree (VCT)

Status: **implemented**, and materialized.
A canonical `vct:///…` point names a location, the link table binds it to an absolute OS path, and the point exists on disk inside `<data_dir>/vct/` — a symlink for a project or a reserved point, a real directory of symlinks for a workspace.
The design borrows the idea of a mount from a filesystem/VFS: one tree walked by path, whose entries are links to storage that lives elsewhere.
Its scope is the project registry (`vct:///projects/<name>`), one **grouping layer** over it (`vct:///workspaces/<slug>`, §9) and the reserved system link `vct:///genesis-source` (Genesis's own source checkout, §8).
`docs/vct-links.md` is the authoritative record for the materialized tree, the link vocabulary, virtual-node execution, the prompt-teaching contract and the retirement of `foreign_repos`; this record owns the namespace, storage, context rendering, the registry API and the migration history.

This record replaces the earlier heavyweight proposal (workspace rootfs, a symlink farm per agent, shared pinned read-only views, per-link review) with ordinary symlinks in one tree plus an executable, read-only workspace node.

## 1. Scope

The VCT provides six things and nothing more:

1. A canonical, parseable **namespace** for repositories (`vct:///projects/<name>`) — `EvoGit.VCT.Path`.
2. A machine-local **link registry** (SQLite `vct_links` in the task store) binding those points to absolute OS paths — `EvoGit.VCT`, `EvoGit.VCT.Link`, `EvoGit.VCT.Links`, `EvoGit.VCT.Table`.
3. A **materialized root** at `<data_dir>/vct/` — always a git repository (`EvoGit.VCT.Root`), never a code repository — where every point has a physical path, synced by `EvoGit.VCT.Materialize` (`vct-links.md` §3–§5).
4. A **spatial-dimension annotation** (`%EvoGit.Core.ContextNode{}.vct_path`) and an optional **global context level** rendered ahead of the in-repo context chain.
5. One **reserved system link** at `vct:///genesis-source`, giving Genesis's own source checkout a VCT identity (§8).
6. One **grouping layer** over project links — workspaces at `vct:///workspaces/<slug>` with an ordered member list, materialized as a real directory, and executable as a read-only **virtual node** (§9, `vct-links.md` §6).

Everything else that the word "virtual tree" might suggest is out of scope.

## 2. Invariants (verify before touching any of these)

- A `vct:///` point is RESOLVED at task admission (`RuntimeOpts.admit_task_path/1`): a project or reserved link point becomes that project's absolute OS path and runs an ordinary task there, a workspace point becomes a read-only **virtual node**, and only a point that names nothing is refused (`{:error, :vct_link_unresolvable}`, §9.3).
- An **ordinary** task runs in one concrete repo worktree; `opts[:path]` is still the primary repo and the worktree/branch layout is untouched.
  Only a virtual-node task has no worktree, no branch and no merge (`vct-links.md` §6).
- **Foreign repositories still work and are legacy**: `%EvoGit.Core.ForeignRepo{}` keeps read-only vs writable (`writable`), absolute OS paths (`root`) and `base_sha`, and is passed through task opts exactly as before; downstream it becomes the same `%EvoGit.Core.LinkedRoot{}` list a workspace's members produce (`vct-links.md` §8).
- **In-repo references stay relative**: a node is still `"./src/auth"`, byte-identical to before; no `vct:///` URL is ever written where a node path is expected.
- **The project list stays project-only**: the reserved system link `vct:///genesis-source` never appears in `projects/1` / `search/2`, so the dashboard project palette, project auto-activation and the `ListProjects` agent command are unchanged.
- The prompt block listing extra roots is `# Linked Projects` (`EvoGit.Core.LinkedRoot`), rendered from either input; the `foreign_repos` task option and its configuration key are unchanged.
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
  .gitignore                         # written at boot when absent
  projects/genesis -> /home/me/Source/genesis          # a linked project (ignored)
  genesis-source     -> /home/me/Source/genesis        # a reserved system link (ignored)
  workspaces/foobar/                 # a real directory, tracked
    CONTEXT.md                       # the virtual node's context (committed)
    genesis -> /home/me/Source/genesis                 # a member link (ignored)
```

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

The root repository exists from boot — the VCT child creates it (idempotent, an existing `.git` is reused) together with the boot `.gitignore` — so a context write never has to initialize git:

- non-blank content is staged and committed as `Update global context`; a clean tree commits nothing;
- the `.gitignore` excludes `projects/`, `genesis-source` and `workspaces/*/*`, re-including `workspaces/*/CONTEXT.md`, so the tree stays context-only and portable;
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
- A virtual-node task reads its in-tree chain from the workspace's real directory, whose `CONTEXT.md` is tracked by the VCT repository; its linked projects contribute their own contexts only when the agent reads them.
- The rest of the `<context>` block is unchanged: authority paragraph, `# Linked Projects` table, repo notes, quality guidance, background-job snapshot and clock are all injected by `EvoGit.Agent.ContextBuilder` as before, plus the short VCT teaching section (`vct-links.md` §7).
- The message-#1 byte-identity / refresh contract is unchanged: dynamic context is assembled into the first user message, compression refreshes append a runtime-context message rather than rewriting `[system, first_user]`.

The VCT therefore changes **what can appear at the top of the tree** and **what location a task may run in**, not how context is assembled or refreshed.

## 7. The VCT project registry

The dashboard project list is a **persistent, capped registry of project links**.

- Opening or creating a project links it (`EvoGit.VCT.link/2`), which refreshes `last_opened_at` and materializes the point; linking an already-linked normalized OS path is idempotent and keeps the existing point.
- Registration derives a stable, deduplicated `vct:///projects/<basename>` point (a basename collision gets `-N`), updates the name only for a non-blank name, and **re-points** a same-named point whose recorded OS path is gone instead of accumulating a second point. A new path is never required to exist.
- The registry is **capped**: `EvoGit.VCT.max_projects/0` is 100 by default (app env seam `:vct_max_projects`); linking beyond the cap evicts the oldest points (`nil` `last_opened_at` counts as oldest, deterministic tie-break), so the table stays bounded and newest-first.
- `%EvoGit.VCT.Link{point, path, name, kind, last_opened_at, members, description}` is the single link struct (a project link carries `members: []` and a `nil` `description`); `EvoGit.TaskRegistry` carries no project API, and the only project topic is `"vct"`.
- PubSub: every successful link mutation publishes exactly one node-aware `{:vct_updated, node()}` on `"vct"`; a successful `put_global_context/1` publishes the same message, and broadcasts are best-effort.
- Cross-node access: `EvoGit.AgentScheduler.RemoteAPI.projects/0 | link_project/2 | forget_project/1`, mirrored by `EvoGit.RemoteNode.projects/1 | link_project/3 | forget_project/2` and `EvoDash.NodeContext.projects/1 | link_project/3 | forget_project/2`.
- Agent command: `ListProjects.list_projects` (`EvoGit.Agent.Tools.ListProjects`) lists this node's project links newest-first.

The registry is **project-only where it is visible**: `projects/1` and `search/2` exclude reserved system links (§8) and workspace points (§9), so the cap, the palette and the agent command never see them; `:include_workspaces` opts a caller into the workspaces, and existing callers are unchanged. Reserved and workspace points are still resolvable by point and by OS path through `resolve/1`, `link_for_path/1` and `vct_path_for/2`.

**Dashboard.** The Projects palette lists the persisted VCT projects newest-first and renders the link `point` (`vct:///projects/<name>`) as the primary identity with the OS path as the secondary line.
Opening or creating a project links it, "Forget project" is offered for local AND remote nodes, and the palette reloads on `{:vct_updated, node}`.
Ordering is by link recency only.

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
- **The project list/palette is untouched**: no reserved point appears in `projects/1`, `search/2`, the dashboard palette or `ListProjects`.
- **Ordinary task execution is untouched**: `reflect` tasks are repo-less and have no worktree; every other task still runs in one concrete repo worktree with unchanged `foreign_repos`.
- **Nothing becomes user-editable in the VCT**: the link exposes a location, not an editor; the source gate, clone/update actions and configuration stay where they are.

## 9. Workspaces — grouping projects, and the one virtual node

A **workspace** is a link of kind `"workspace"` at `vct:///workspaces/<slug>`, carrying a display name, an ORDERED member list and an optional description.
It owns no bytes of its own: `vct_links.path` is NULL for it and it has no owning OS path.
It IS materialized — as a real, git-tracked directory holding one symlink per resolved member — and it IS an execution path: a task started on it runs as a read-only **virtual node** (`vct-links.md` §6).

### 9.1 Members

A member is a reference to a project, stored as a string-keyed map `%{"point" => "vct:///projects/x"}` and/or `%{"path" => "/abs/path"}` (both keys are always written, the unset one as `nil`; at least one must be set).
Resolution is point-first: the `point` is looked up as a link, and only when it does not resolve is the exact normalized OS `path` looked up.
A member whose link no longer exists is skipped and **reported** — `EvoGit.VCT.workspace_members/1` returns it under `:missing` — and is never silently dropped and never auto-created; it also gets no symlink.
Membership is metadata, not a filesystem probe, so naming an unlinked path is legal.
The resolved members are exactly the read-only roots a virtual-node task receives, through the same `%EvoGit.Core.LinkedRoot{}` representation `foreign_repos` funnels into (`vct-links.md` §8).

### 9.2 Nesting — exactly one level

A workspace may not be a member of another workspace: creation rejects it with `{:error, {:member_is_workspace, point}}`.
Resolution additionally reports such a stored member as `:nested` and never expands it.
Nesting is therefore exactly one level deep, and cyclic workspaces are structurally impossible rather than merely forbidden.

### 9.3 The virtual node — executable, read-only, no worktree

A task may start on a workspace point: it runs with the workspace's physical path as its working directory, with no worktree, no branch and no merge, and every write tool is blocked at both the dispatch layer and the sandbox layer while the context tools stay available.
`EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/1`, called from `start_task`, admits a workspace point as a virtual node and a point that resolves to a real project as an ordinary task in that project's repository; a point that names nothing (no row, an unparseable `vct:` binary, a dead VCT server) is refused with `{:error, :vct_link_unresolvable}`.
A virtual-node task is NOT pausable and is non-persistent (`persistent_state` forced `false`), and its subagents inherit the node.
The full model — the two enforcement layers, why both, the context exception, the completion-time VCT commit and what the task result records — is `vct-links.md` §6.

### 9.4 Storage — additive

Migration `20260815000011_vct_workspace_mounts` rebuilds the link table with a NULLABLE `path` plus `members` (JSON array, order significant) and `description`, and preserves every existing git-point row byte-identically.
`…000007_vct_mounts` remains the create site and the legacy fan-out; the rebuild runs only against the old shape and is a no-op afterwards; migration 12 renames the table to `vct_links` without touching the shape.
Workspaces are **uncapped**: `max_projects/0` bounds project links only, so no cap, eviction or count ever touches a workspace.
A workspace is never an OS-path owner either — `link_for_path/1` ignores it (a link without a path can never be a path prefix), and one OS path still never belongs to two links.

### 9.5 API, RPC and entry points

`EvoGit.VCT` gains `create_workspace/3` (idempotent create-or-update keyed by the point derived from the name), `workspaces/1`, `workspace_members/1`, `workspaces_for/1` and `workspace_point?/1`, plus `:include_workspaces` on `projects/1`/`search/2` (default `false`, so existing callers are unchanged) and `forget/1` by point or by bare workspace name.
The node-aware RPC pairs are `EvoGit.AgentScheduler.RemoteAPI.workspaces/0` + `create_workspace/3` + `workspace_members/1` + `workspaces_for/1`, mirrored by `EvoGit.RemoteNode.workspaces/1` + `create_workspace/4` + `workspace_members/2` + `workspaces_for/2`.
Workspaces surface on the dashboard's Projects surface, and operators have a command: `mix vct.workspace list|show|create`, idempotent like the API, for example

```
mix vct.workspace create foobar --member vct:///projects/genesis --member vct:///projects/genesis-doc --member vct:///projects/evoclass --description "…"
```

### 9.6 The worked example

`vct:///workspaces/foobar` is the seeded live example: the running instance holds that workspace row, grouping the `genesis`, `genesis-doc` and `evoclass` projects.
Its physical path `<data_dir>/vct/workspaces/foobar` is a real directory holding `genesis`, `genesis-doc` and `evoclass` symlinks plus its own tracked `CONTEXT.md`, and a task started on the point runs there read-only.
It is created through the same command (or `EvoGit.VCT.create_workspace/3`, or the RPC pair) — no special path exists behind it and no code seeds it.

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
| `create_workspace(name, members, opts \\ [])` | idempotent create-or-update at the point derived from the name, with an ordered member list and `:description`; `{:error, {:member_is_workspace, point}}` for a nested workspace, `{:error, {:invalid_member, ref}}` / `{:error, :invalid_members}` for a bad list |
| `workspaces(opts \\ [])` | **workspace** points newest-first; `:limit` as in `projects/1`; uncapped |
| `workspace_members(point_or_name)` | `{:ok, %{workspace:, members:, missing:, nested:}}` for a workspace point or bare name; `{:error, :not_found \| :not_a_workspace \| :invalid_point}` |
| `workspace_entries/1` | EVERY workspace with its members already resolved, in ONE call (never loop `workspace_members/1` per workspace); a dead server degrades to `[]` |
| `workspace_entries/2` | ONE workspace with FLAT member entries (`:point`, `:name`, `:path`), stored order, `:missing`/`:nested` unexpanded |
| `workspaces_for(project)` | the workspaces whose members cover a project point, bare project name or absolute OS path, newest first (`[]` when none) |
| `workspace_point?(term)` | total, process-free predicate for `vct:///workspaces/…`; the virtual-node gate |

`EvoGit.VCT.Table` keeps the pure rules, including `project_links/1` for the visible project list.

Task admission sits outside this surface: `EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/1` rewrites a `vct:///` point into the OS path the task runs in — a workspace point into its physical directory plus `:vct_point` and `:virtual_node: true`, a project or reserved link point into its link target plus `:vct_point` — and refuses an unresolvable point with `{:error, :vct_link_unresolvable}` (§9.3).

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
- The VCT child starts **after** `EvoGit.Store` (its table lives there) and **before** `EvoGit.TaskRegistry` (so every later reader finds a ready list); at start it ensures the root repository and reconciles materialization.
- Tests are `async: true` and touch only pure modules or isolated instances:
  - `vct/path_test.exs` — parsing, normalization, rejection of non-local authorities / dot / control segments, and the parse/format round-trip, including that no accepted point can escape the VCT root when joined.
  - `vct/link_test.exs` and `vct/table_workspace_test.exs` — the pure member/link rules: member normalization and validation, `{:member_is_workspace, point}`, one-level nesting, `:missing`/`:nested` resolution, `project_links/1` and the workspace namespace predicates.
  - `task_registry/vct_path_admission_test.exs` — `admit_task_path/1`: a workspace point admitted as a virtual node, a point resolving to a project admitted as an ordinary task in that project's repository, `:vct_link_unresolvable` for an absent row, an unparseable `"vct:garbage"` or a sub-path, and ordinary paths admitted unchanged.
  - `store/vct_workspace_mounts_migration_test.exs` — the guarded rebuild: legacy rows preserved, new columns NULL, the current shape asserted, and the no-op re-run.
  - `store/vct_links_migration_test.exs` — the legacy→link-table move + drop + cap, the fresh-database path with no `projects` table, and the rename migration applied twice against both shapes.
  - `vct_test.exs` — link idempotency and dedup, portability re-pointing, resolution, newest-first ordering, search, the cap/oldest-eviction rule, reserved system links (boot seeding, point-addressed no-op / re-point / move, exclusion from `projects/1` and `search/2`, exemption from the cap, `{:error, :reserved_point}` on forget), broadcasts, global-context git initialization, degradation with an unavailable store or dead server, and durability across a server restart.
  - Materialization behaviour: idempotent create, a re-point replacing a stale symlink, a real file at a physical path never deleted, a member removed from a workspace losing its symlink, and degraded mode on a host without symlinks leaving the table authoritative.
  - Virtual-node behaviour: every write tool refused with the read-only error, the context tools allowed with the completion-time commit staging the node's own directory, and a sandbox spec that grants no writable root inside the node.
  - `store/operations/vct_links_test.exs` — newest-first ordering, string-keyed entries with a loaded `DateTime`, the atomic replace-all write (including a rolled-back failure) and disk-full mapping.
- **Equivalence expectation**: with an empty global context and an unlinked repo, every rendered context chain, node `path`, `repo_id`, linked-projects block, worktree path and prompt is byte-identical to before the VCT, apart from the added VCT teaching section (`vct-links.md` §7).

## 12. Planned next steps

The following are design intent, **not implemented**:

- **`vct://<host>/<path>` — remote/cross-node links.** The URL format reserves the authority segment, and `Path.parse/1` already returns `:non_local_authority`; no transport or resolution exists.
- **Global-context UI.** There is no dashboard editor for `<data_dir>/vct/CONTEXT.md` or for a workspace node's `CONTEXT.md` yet; they are written through the API and the context tools only.
- **Capability links as future links of git repos** — skills, memory and MCP servers expressed as ordinary git repos linked at a point, so no new backend is needed per kind. `vct:///genesis-source` (§8) is the **first system link** and the proof of the reserved-point mechanism, but it is the only one built.
- **Nested / submodule links.** The link model has no `parent`/`path_in_parent` yet; submodules remain indistinguishable from an unrelated repo at an absolute path.
- **Retiring `foreign_repos`.** The convergence is done and the removal checklist is written (`vct-links.md` §8), but the feature, its configuration key and its input shape are still live as the legacy input adapter behind `EvoGit.Core.LinkedRoot.from_foreign_repos/1`.
- **A user-facing entry for a virtual node.** No dashboard surface, MCP tool or Assistant flow starts a task on a workspace point yet: they all require an absolute project path, so a virtual node is reachable through the task API (`EvoGit.TaskRegistry.start_task/2` and its `RemoteAPI` mirror) only.
- **Materialization hardening.** Materialization is now real, so the concerns the earlier design used to defer are live risks rather than hypotheticals: a link target that changes (or disappears) under a running virtual node is not detected mid-run, a symlink is only as safe as the process that creates it, and degraded contexts have no operator-facing surface (open questions in `vct-links.md` §11).

Open questions:

1. Should the global context be one per machine (today's single `<data_dir>/vct/CONTEXT.md`) or per workspace/project?
2. When remote links arrive, is the authority a host identity or a named connection, and how does a link point stay stable across hosts?
3. Should `kind` grow beyond `"git"`/`"workspace"` in the in-memory model before any other kind exists, or only when the first one is built?
4. Should `forget/1` become `unlink/1` so the API matches the link vocabulary?
5. What should a workspace do with two members whose points share a last segment (a symlink-name collision)?
