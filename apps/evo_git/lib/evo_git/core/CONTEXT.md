# Core

## Intent

Foundational domain models: **Spatial Dimension** (ContextNode — directory/file tree with CONTEXT.md contracts), **Temporal Dimension** (PhyloGraphNode — evolutionary git operations), **multi-repo references** (ForeignRepo — legacy cross-repository reference, kept as an input adapter), the ONE extra-root funnel (**LinkedRoot** — foreign repos and VCT workspace members converge on one read-only-root list) and the **project unit** (**Workspace** — one workspace point plus its ordered member repositories, the value a workspace run is admitted on).
All git operations delegate to `EvoGit.Adapters.Git`.

## Routing Table

None — leaf directory (modules: `context_node.ex`, `context_scope.ex`, `phylo_graph_node.ex`, `foreign_repo.ex`, `linked_root.ex`, `workspace.ex`).
The persisted task struct is NOT here: `EvoGit.TaskInfo` is `lib/evo_git/task_info.ex` (owning detail: `lib/evo_git/CONTEXT.md` + `store/`).
Of this directory's four structs, only `ForeignRepo` is persisted (as JSON nested in `TaskInfo.opts[:foreign_repos]`, so it round-trips string-keyed); `ContextNode`, `PhyloGraphNode` and `LinkedRoot` are runtime-only and never touch the store.

## API Surface

### `EvoGit.Core.ContextNode` (`context_node.ex`)

Struct: `path`, `repo`, `vct_path` (`nil` by default), `repo_id` (defaults to `"primary"`), and the optional workspace facts `workspace` (`nil`) + `member_worktrees` (`%{}`), which an ordinary node never carries.

`path` is ALWAYS the in-repo relative `"./…"` string and is never derived from `vct_path`; `vct_path` is the node's canonical Virtual Context Tree URL (`vct:///projects/foo/src/auth`, see `EvoGit.VCT.Path`) when the node's repository root has a VCT LINK, else `nil`.

`vct_path` is INTERNAL METADATA, not a path: it is never rendered as a CONTEXT.md file path, never used to expand a file, and the VCT read behind it is TOTAL (a missing VCT server, a repo with no VCT link or a relative/invalid node path all yield `nil`).
A VCT point is a namespace address, never a prompt path: its physical path (`<data_dir>/vct/<segments>`, `EvoGit.VCT.root_dir/0`) may be a symlink to the OS path or a workspace directory, and `vct_path` stays metadata regardless.

| Function | Description |
|---|---|
| `is_ignored?/1,2` | Checks if the node's path (or any parent) is gitignored; `/2` accepts `:workspace` + `:member_worktrees` and probes a member's OWN worktree for a member-relative path, while a workspace-level path is never ignored |
| `normalize_relpath/1` | Normalizes a relative path to canonical `"./foo/bar"`; raises on absolute paths; `""`/`"."` → `"./"`; only trims/normalizes separators + prepends `"./"` (it does NOT collapse interior `..`/`.` segments; UNCHANGED by the VCT). ⚠️ `EvoGit.Agent.Tools.Shared.normalize_relpath/1` is a DIFFERENT function with the same name and returns `{:error, msg}` for absolute paths instead of raising |
| `load/2,3` | Creates ONE ContextNode from a filesystem path (`repo_id` for multi-repo); sets `vct_path` via the single-node read `EvoGit.VCT.vct_path_for(repo_path, normalized_path)` — `nil` when the repo has no VCT link or the server is down |
| `hierarchy_nodes/2,3` | Full chain of ContextNodes from repo root to given path (`{:ok, nodes} \| {:error, :invalid_path}`); the chain is built syntactically and its `vct_path`s come from ONE batched `EvoGit.VCT.vct_paths_for/2` read for the WHOLE chain (never one VCT call per level), one node per path with `vct_path` alone degrading to `nil` |
| `build_context/2,3` | Assembles full AI-ready context string by traversing hierarchy (directories only; scoped per `EvoGit.Core.ContextScope`, then YAML frontmatter stripped via `EvoGit.Skills.strip_front_matter/1` + per-stage truncation); `build_context/2` is `build_context/3` with `[]` and stays BYTE-IDENTICAL |

`build_context/3` takes `opts`: `:virtual` (boolean, default `false` — the task runs in a VCT VIRTUAL NODE, a workspace point, not a worktree), `:vct_point` (`"vct:///…"` | `nil`, default `nil`), and the WORKSPACE-RUN facts `:workspace` (the plain string-keyed workspace facts map, default `nil`), `:workspace_root` (the workspace's physical directory, overriding `workspace["path"]`), `:member_worktrees` (`%{member_id => worktree_path}`, default `%{}`) and `:view_dir` (the agent's workspace view directory).
`virtual: false` with no `:vct_point` and no `:workspace` renders the location block BYTE-IDENTICALLY to the 2-arity form (hard requirement: message #1 of every existing prompt is unchanged); a project task WITH a point only GAINS one `VCT point: '<point>'` line after its worktree line.
`virtual: true` claims NO worktree: it says the run is a VCT virtual node, names the point AND the physical path (the `repo_path` argument), keeps the cwd/relative-path subagent lines with shared-virtual-node wording, and leaves the `<context>` header/stages untouched.
The point comes from `opts` ONLY — `ContextNode` never asks the VCT server for it, so a degraded VCT costs no location line.

A WORKSPACE run (`:workspace` non-empty) makes `node_path` WORKSPACE-RELATIVE: `"./"` is the workspace itself and `"./<member-id>/src"` is inside member `<member-id>`.
Its stages are the (optional) VCT global stage, then the WORKSPACE's own `CONTEXT.md` labelled `File: ./CONTEXT.md` and read from `:workspace_root`, then each REACHED member's chain read from ITS worktree (`File: <member-id>/CONTEXT.md`, and for a deeper node path the member's ancestor stages up to the assigned node).
The workspace stage and a member root render `:shared` when they are ancestors (including every member root for a `"./"` agent), and the assigned node renders `:all`; each member's chain renders EXACTLY ONCE (members are addressed by id, never by symlink).
The location block replaces the worktree line with `Current Workspace: '<point>' (not a git repository)`, keeps `Current Assigned Node: '<node_path>'`, names the view dir, and states the view path is fixed; every non-workspace line stays byte-identical.

> The agent loop calls `build_context/2` and `EvoGit.Skills.hierarchical_skill_names/2` separately — there is no combined context+skills load function. `hierarchical_skill_names/2` has live callers in the session setup path — `EvoGit.Agent.Session.Setup.build_initial_state/3` (`agent/session/setup.ex`, skill loading at agent startup) — and `agent/tools/skill/skill_list.ex`.

### Two-Scope CONTEXT.md (Shared vs Local)
A `CONTEXT.md` may carry ONE divider line, the literal `<!-- genesis:local -->` (`EvoGit.Core.ContextScope.marker/0`): text before it is **Shared** (the node AND its descendants), text after it is **Local** (ONLY agents assigned to that directory), and the divider line itself is NEVER rendered.
The VCT global stage and EVERY ancestor stage render SHARED ONLY (`:shared`), so a parent's node-local note never reaches a leaf agent.
The ASSIGNED node — the LAST element of `hierarchy_nodes/2`, which is the root itself for `build_context("./", repo)` — renders the WHOLE file (`:all`).
Scope selection runs on the RAW content FIRST; front-matter stripping and per-stage `context_max_bytes` truncation then run on the SELECTED text, so front matter belongs to the Shared part.
A divider-less file renders BYTE-IDENTICALLY to the pre-scope output (the invariant that keeps every existing prompt stable), and a stage blank after scope selection is skipped: an all-Local ancestor contributes no stage, while an all-Local assigned node still renders ONE stage with empty Shared.
The divider/splice primitives live in `EvoGit.Core.ContextScope`; the design record is `docs/context-scopes.md`.

### Node identity & path semantics (canonical definition)
A context-tree node is identified ONLY by the pair `{%ContextNode{}.repo_id, %ContextNode{}.path}` — there is no id, hash or registry row; `path` is ALWAYS a relative directory path from that repo's root (`"primary"` or a foreign repo id), in canonical `"./foo/bar"` form with `"./"` as the root; `vct_path` is derived METADATA and takes no part in identity.
`repo` is the absolute base path the relative `path` is expanded against (`Platform.safe_expand(node.path, node.repo)`); runtime callers pass the agent's WORKTREE, so the same relative path resolves inside that worktree.
`ContextNode.repo_id` has NO production reader — the live identity travels in `AgentSpec.repo_id`, `AgentScheduler.AgentState.repo_id` and the pdict key `:evogit_repo_id`, and only tests assert the struct field itself.
`load/2,3` performs NO existence/type check (paths may not exist yet); `@enforce_keys [:path, :repo]` (`vct_path` defaults to `nil` and is never enforced).
Directory-ness is decided at READ time: `hierarchy_nodes/3` is purely SYNTACTIC (it splits the normalized path into `["./", "./a", "./a/b", …]` and includes the target itself), and `build_context/2` drops every node whose expanded path is not `File.dir?/1`, so a file-shaped node path silently contributes no `File: …/CONTEXT.md` block.
`hierarchy_nodes/3` rejects absolute paths and raw `..`-prefixed input with `{:error, :invalid_path}`; the `..` guard is `String.starts_with?(relative_path, "..")` on the RAW argument, so an interior `..` (`"a/../b"`) is accepted and produces literal `".."` segments while a legitimate directory named `..foo` is rejected.
The absolute-path guard is host-dependent `Path.type(relative_path) == :relative` (`context_node.ex:146`), whereas `normalize_relpath/1` uses the cross-platform `Platform.absolute_path?/1` (`platform.ex:275-287`, which also matches `C:\`/`\\` on any host) — so a Windows-absolute node path passes the guard on a non-Windows host and then RAISES from `normalize_relpath/1` instead of returning `{:error, :invalid_path}`.
There is NO children-discovery function in this directory: the ancestor chain (root → node) is the only tree walk, and the lone children listing is `PhyloGraphNode.list_immediate_children/2` (git `ls-tree` at `node.current_commit`, test-only caller).
Task admission of a ROOT node path is stricter than `load/2,3`: `EvoGit.Runtime.Helpers.validate_node_path/2` requires an existing directory that contains a `CONTEXT.md` (except literal `"./"`), and subagents' node paths are dirname-coerced from file paths at spawn.
No virtual/synthetic/file/skill node types exist: skills are per-DIRECTORY frontmatter on the same directory nodes (`EvoGit.Skills.ContextIntegration.hierarchical_skill_names/2` walks the same hierarchy and keeps existing dirs only; `find_skill_node/3` returns a plain relative node path).
`is_ignored?/1` returns `true` when the path or ANY parent is gitignored, and `false` (not an error) when `git check-ignore` fails.
A WORKSPACE node path is WORKSPACE-RELATIVE: `"./"` is the workspace itself, `"./<member-id>"` is that member's root and `"./<member-id>/src/auth"` is inside member `<member-id>`.
`build_context/3` with a non-empty `:workspace` renders the workspace's own `CONTEXT.md` from `:workspace_root` and each REACHED member's chain from `member_worktrees[member_id]` — a member with no worktree renders nothing; a workspace-level path that names no member renders only the workspace stage.
`ContextNode` has NO repo-list field on an ordinary node: the workspace facts arrive as `build_context/3` opts (and optionally on the struct as `workspace`/`member_worktrees`), so a plain node keeps reading every stage from the ONE `repo` base (`Platform.safe_expand(node.path, node.repo)`).
A workspace's physical directory never gets a `vct_path`: `EvoGit.VCT.vct_path_for/2` answers only from file links and a workspace link owns no OS path, so a workspace-level node carries `vct_path: nil` and its identity reaches the prompt through the `:workspace`/`:vct_point` opts.

### A non-git `repo` directory (a VCT workspace physical dir)
The chain and every stage are GIT-INDEPENDENT: `hierarchy_nodes/2,3` is purely syntactic and `stage_from/4` uses only `File.dir?/1` + `File.read/1`, so `repo` may be ANY real directory — including `<data_dir>/vct/workspaces/<slug>`, which is neither a git repository nor one of its member repos.
`Runtime.VirtualNode` still uses the plain form: it passes the workspace's physical directory as `repo_path` with `node_path "./"`, so the workspace's OWN `CONTEXT.md` renders as the root stage `File: ./CONTEXT.md` (scope `:all`, it being the last node) and `EvoGit.VCT.global_context()` is the only stage above it.
Every node rooted in a workspace PHYSICAL path has `vct_path: nil`: `EvoGit.VCT.Table.link_for_path/2` drops a link with no OS path (`vct/table.ex:295-314`) and a workspace link owns none, so no `vct:///workspaces/…` URL is ever produced for a file.
A member repo's own `CONTEXT.md` in a WORKSPACE RUN is read from that member's WORKTREE (never the real repo, never through the view-directory symlink) and labelled `File: <member-id>/CONTEXT.md`.
`is_ignored?/1,2` is the ONLY git-dependent read on such a node: `/2` probes the member's OWN worktree with the member-relative path, and a workspace-level path is never ignored, so subagent validation must pass the workspace facts (`AgentScheduler.Subagents.validate_subagent_not_ignored/1` currently calls the plain `/1` on a node with no workspace facts).
`PhyloGraphNode` is ONE `{repo, base_commit, current_commit}` tuple, so a workspace root has no single repo/commit to give it (a virtual-node run passes `phylo_node: nil` and needs a per-repo graph instead).
`ForeignRepo.resolve/2` and `normalize_path/2` compare LEXICAL absolute paths (`Platform.safe_expand` never resolves symlinks), so a member addressed through its workspace symlink is NOT inside that member's own `root` — per-member identity needs real paths or a per-member root.

### `EvoGit.Core.LinkedRoot` (`linked_root.ex`) — the ONE extra-root funnel
`for_task(foreign_repos, workspace_members) :: {[%__MODULE__{}], [String.t()]}`: foreign-repo roots first (input order, `writable: true` only when the repo says so), then one `kind: :workspace_member`, `writable: false` root per RESOLVED member, deduped by normalized absolute path (first wins) — plus the points that resolved to nothing.
`workspace_members` accepts the `{:ok, resolution}` returned by `EvoGit.VCT.workspace_members/1` (`%{members: [%Link{}], missing: [ref], nested: [ref]}`), the bare resolution map, or a bare member list; anything else degrades to `{[], []}`.
A member root is `EvoGit.VCT.link_target(point)` → `EvoGit.VCT.physical_path(point)` → the member's recorded `path`; its `id` is the point's LAST segment (the member's symlink name in the workspace directory) and its `point` is the canonical `vct:///…`, so ONE call already yields what a per-member context chain needs (`root` for `ContextNode.load("./", root)`, `point` for the location block, `id` as the symlink node path).
`kind` is exactly `:foreign_repo | :workspace_member` and a workspace member is read-only BY CONSTRUCTION, so a writable or primary member would need both the enum and the flag extended.

### `EvoGit.Core.ContextScope` (`context_scope.ex`)

The ONE source of truth for the two-scope divider: PURE (no file/system I/O, no config reads), so it is safe anywhere and cheap to test.
It operates on RAW content — callers apply scope selection BEFORE front-matter stripping and truncation — and slicing is exact byte work (`Regex.run/@divider … return: :index` + `binary_part/3`), never a `split("\n")`/re-join, so CRLF files round-trip.

| Function | Description |
|---|---|
| `marker/0` | The divider literal `"<!-- genesis:local -->"` |
| `split/1` | `%{shared: String.t(), local: String.t()}` — text before/after the divider LINE, the line excluded from both; no divider → `%{shared: content, local: ""}` |
| `scope_content/2` | Selected text for `:shared \| :local \| :all` (divider excluded; `:all` = `shared <> local`, byte-identical to the input when divider-less; `:local` is `""` there) |
| `splice/3` | FULL content with the selected region replaced by `new_region`, the divider line (with its exact ending) and the OTHER region preserved byte-for-byte; no divider → `:all`/`:shared` yield `new_region`, `:local` returns the content unchanged (guard with `has_local?/1`) |
| `has_local?/1` | `true` iff a divider line is present |
| `parse_scope/1` | `{:ok, :shared \| :local \| :all} \| {:error, message}` for untrusted tool args (`"shared"/"local"/"all"` or the atoms); total, NEVER raises, the message names all three values |

Matching rules: ONE line-anchored pattern `~r/^[ \t]*<!-- genesis:local -->[ \t]*\r?\n?/m`, leading/trailing whitespace on that line tolerated, the FIRST occurrence wins (a later one is ordinary Local text), and there is NO Markdown fence awareness — a divider line inside a ``` block still splits.
Headings stay free-form: the divider is the only structural requirement.

### `EvoGit.Core.PhyloGraphNode` (`phylo_graph_node.ex`)

Struct: `repo`, `base_commit`, `current_commit`.

| Function | Description |
|---|---|
| `new/1,2` | Initializes a node (base and current commit at given ref) — used by the runtime phases (genesis, evolution, skill_extraction) |
| `find_merge_base/2` | Finds common ancestor between two nodes — used by `phylo_graph_node_test.exs` |
| `add_and_commit/2` | Stages all changes and commits; returns updated node — used by `phylo_graph_node_test.exs` |
| `crossover/2` | Merges another node's commit; detects conflicts — used by `phylo_graph_node_test.exs` |
| `get_conflict_files/1` | Lists currently conflicting files — used by `phylo_graph_node_test.exs` |
| `current_head/1` | Resolves HEAD SHA for a repo path — used by `Runtime.Helpers`, `Runtime.Genesis`, `Runtime.SkillExtraction` |
| `list_immediate_children/2` | Lists direct children of a path at the node's commit — used by `phylo_graph_node_test.exs` |

`base_commit`/`current_commit`/`repo` NEVER reach prompt text: the SHAs live only in registration metadata (`spec.phylo_node`) and the summary row's `current_commit` (published by the agent's session), and are consumed by git operations + the worktree checkout (`Worktrees.create_worktree` uses `spec.phylo_node.current_commit`); `PhyloGraphNode.new/2` (`phylo_graph_node.ex:23-24`) is the only constructor and `repo` is a repo/worktree path used solely for git calls (`Git.merge_base`/`status`/`rev_parse`/`run`). No SHA is ever interpolated into prompt text.

### `EvoGit.Core.ForeignRepo` (`foreign_repo.ex`) — LEGACY

Struct: `id` (string), `root` (absolute path), `description` (string | nil),
`writable` (boolean, default `false`), `base_sha` (string | nil, default `nil` = HEAD).

| Function | Description |
|---|---|
| `new/3` | Creates a ForeignRepo struct with expanded root path; opts `:description`, `:writable` (non-`true` coerced to `false`), `:base_sha` (blank → `nil`) |
| `normalize/1` | Coerces any persisted/task-opt shape into a `%ForeignRepo{}` struct (`%ForeignRepo{}` passthrough; atom-keyed or string-keyed maps; `"path"`/`:path` accepted as a root fallback; `"writable"`/`"base_sha"` read with defaults `false`/`nil` when missing — legacy persisted rows round-trip safely); returns `nil` for unparseable input (callers map lists through it and drop `nil`s). Needed because `TaskInfo.opts` persist to SQLite via `Store.Codec` JSON and come back with `:foreign_repos` as STRING-keyed maps — raw dot-access crashes with `KeyError`. Used centrally by `TaskRegistry.MergeContext` and `Runtime.Helpers.merge_foreign_repos/2` |
| `primary_id/0` | Returns the primary repo identifier (`"primary"`) |
| `primary?/1` | Checks if a repo id is the primary repo |
| `normalize_path/2` | Normalizes an absolute path to a relative path within this repo (prefix-matches `repo.root` only) |
| `resolve_path/2` | Determines which repo a path belongs to; returns repo id and relative path — delegates to `resolve/2` (3-tuple contract preserved) |
| `resolve/2` | Like `resolve_path/2` but returns a 4-tuple `{:ok, repo, base_dir, rel_path}`: for a WRITABLE repo it intercepts the persistent-worktree prefix `<root>/.genesis/foreign_repos/<id>` BEFORE the generic `root` match, returning the worktree as `base_dir` with `rel_path` taken RELATIVE TO THE WORKTREE (`<wt>/src/foo` → `./src/foo`, NOT `./.genesis/foreign_repos/<id>/src/foo`; the worktree root → `"./"`); otherwise `base_dir` = `repo.root`. Foreign-first ordering unchanged. Used by `EvoGit.Agent.SubagentProcessing.resolve_subagent_path/4` |
| `worktree_path/1` | Derives a repo's PERSISTENT worktree path `<root>/.genesis/foreign_repos/<id>` (pure; derivable from the two enforced keys, so NO struct field / `@derive` / Codec / dashboard change). Meaningful only for a `writable: true` repo — its lifecycle is owned by `EvoGit.AgentScheduler.ForeignWorktree` |
| `absolute_path?/1` | Checks if a path string is absolute |

`@derive {Jason.Encoder, only: [:id, :root, :description, :writable, :base_sha]}` — the Store/Codec JSON round trip preserves all five fields (encoded `null` for `nil` base_sha). TOML keys in `genesis.toml` `[foreign_repos.<id>]`: `path` (required), `description`, `writable` (default `false`), `base_sha` (default `nil`). A foreign repo is read-only (`writable: false`, `base_sha: nil`) unless `genesis.toml` marks it writable or pins its starting commit — that is a `genesis.toml`-only mechanism.
**Persistent worktree (writable repos)**: `worktree_path/1` derives `<root>/.genesis/foreign_repos/<id>` — the PERSISTENT worktree maintained for every WRITABLE non-primary repo so agents can READ its latest committed state by absolute path. It lives OUTSIDE `.genesis/workers/` (so the `WorktreeManager`'s primary-only init wipe and per-agent `destroy_worktree/3` never touch it) and the repo's MAIN working-copy HEAD is never moved. `resolve/2` recognizes BOTH the root and this worktree path as the same repo (the worktree prefix wins for a writable repo). Create/reset/sync lifecycle (kept after task end) is owned by `EvoGit.AgentScheduler.ForeignWorktree` — see `agent_scheduler/CONTEXT.md`.

### `EvoGit.Core.LinkedRoot` (`linked_root.ex`) — the ONE extra-root funnel

Struct `id`, `root` (absolute OS path), `point` (`"vct:///…"` | `nil`), `description`, `writable` (default `false`), `kind`; `@enforce_keys [:id, :root, :kind]`.
`kind` (`:foreign_repo | :workspace_member`) is the ONLY provenance difference the two inputs keep.
`from_foreign_repos/1` → `[t()]` (roots only): normalizes each entry via `ForeignRepo.normalize/1`, DROPS `nil` entries and the primary (`ForeignRepo.primary?/1`), preserves input order, takes `point` from `EvoGit.VCT.link_for_path/1` (the link CONTAINING the root, so a sub-directory root answers its project's point) and `writable: repo.writable == true`.
`from_workspace_members/1` → `{roots, missing}`: accepts `{:ok, resolution}` | the bare resolution map | a bare member list (`%Link{}` or map), and degrades anything else (including `{:error, _}`) to `{[], []}`.
Per member `root` = `EvoGit.VCT.link_target/1` (a linked project) → `EvoGit.VCT.physical_path/1` → the member's own recorded `path`; `id` = the LAST segment of its point (then its recorded name, then `"workspace-member"`); `writable: false` BY CONSTRUCTION.
`missing` = unresolved members' points (a `:missing` ref contributes only its `"point"`, never its path) ++ `resolution.missing`, `nil`-free and de-duplicated — so `missing` is WORKSPACE-only: a foreign repo root that resolves no point is KEPT with `point: nil` and never reported.
`for_task/2` (`foreign_repos, workspace_members`) is the funnel callers use: `{from_foreign_repos(..) ++ member_roots, missing}` deduped by NORMALIZED absolute path (`Platform.safe_expand` + separator/trailing-separator normalization, first wins, so a foreign repo shadows a duplicate member); `dedupe/1` is private and applied only there.
Every VCT read behind this module is total, so a dead/unlinked VCT costs a `point`, never a root.
`kind` has exactly ONE branch site outside this file — `EvoGit.Agent.ContextBuilder.root_cell/1` renders the persistent-worktree path only for `%{writable: true, kind: :foreign_repo}` — while `access_cell/1` and `writable_note/1` branch on `writable` alone, so a `writable: true` WORKSPACE member would render the `writable` marker with no worktree path.
Callers: `EvoGit.Runtime.VirtualNode.build_spec/2` (a workspace point → `:linked_roots`/`:linked_missing` spec opts) and `EvoGit.Agent.ContextBuilder.build_linked_projects_section/1` (the `# Linked Projects` table, re-funnelling `:foreign_repos` and merging `:linked_roots`).

### `EvoGit.Core.Workspace` (`workspace.ex`) — the project unit of a workspace run

Struct `point` (`"vct:///workspaces/<slug>"`), `slug` (immutable last segment), `name` (editable display name), `description` (`String.t() | nil`), `path` (the materialized directory | `nil`), `members` (`[%Member{}]`, stored order); `@enforce_keys [:point, :slug, :name]`.
Nested `%EvoGit.Core.Workspace.Member{}` (`@enforce_keys [:id, :role, :name]`): `id` (stable for the life of the membership, names the member's workspace symlink), `role` (`"primary"` for the first member, else `"member"`), `name`, `path` (absolute repository path | `nil`), `point` (the member's VCT link point | `nil`).

| Function | Description |
|---|---|
| `from_entry/1` | `EvoGit.VCT.workspace_entry()` map (atom- or string-keyed) or an already-built `%Workspace{}` → `%Workspace{}`; a member with a `nil` path (an UNRESOLVED member) is dropped, a stored non-`"primary"`/`"member"` role is re-derived from position, a missing slug/name is derived from the point |
| `to_map/1` | STRING-keyed map for the task opt / JSON: `"point"`, `"slug"`, `"name"`, `"description"`, `"path"`, `"members"` (each `"id"`, `"role"`, `"name"`, `"path"`, `"point"`) |
| `from_opts/1` | `nil` / `%Workspace{}` / atom-keyed map / string-keyed map → `%Workspace{} | nil`, TOTAL — anything without a usable point is `nil`, so `nil` unambiguously means "not a workspace run" |
| `primary/1` | the `"primary"` member, else the first member, else `nil` |
| `member/2` | the member with that stable `id`, else `nil` |
| `member_ids/1` | every member `id`, in stored order |
| `members_for_node_path/2` | the members a workspace-relative node path reaches: `nil`/`""`/`"."`/`"./"` or a first segment that is not a member `id` → ALL members, `"./<member-id>"` / `"./<member-id>/…"` → that member only (separators normalized, so a Windows-style path scopes the same way) |
| `point?/1` | TOTAL, PROCESS-FREE delegate to `EvoGit.VCT.Table.workspace_point?/1` |
| `describe/1` | short human label `workspace '<name>' (vct:///workspaces/<slug>)` for prompts/logs |

The module is PURE: no filesystem, no process, no VCT server call — the values come from `EvoGit.VCT.workspace_entries/1,2`, from a persisted task opt (`to_map/1` → `from_opts/1`) or from a caller building one by hand.
Admission owns the wiring: `EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/1` resolves a workspace point into `:path` (the workspace directory), `:vct_point`, `:workspace` (`to_map/1`) and `:workspace_point`, and forces `:persistent_state: false`.

## Constraints

- All git operations must go through `EvoGit.Adapters.Git` — no direct `System.cmd` or shell calls.
- `ContextNode.build_context/2` truncates CONTEXT.md content at `context_max_bytes` (default 64 KB, resolved via `EvoGit.Config.resolve([:truncation, :context_max_bytes])`), appending `"\n... [Content Truncated] ..."`. Truncation is UTF-8-safe via `String.byte_slice/3` (works on bytes, adjusts to eliminate truncated codepoints — never splits a multi-byte char). **Any truncation site must use `String.byte_slice/3` — never raw `binary_part/3` on potentially-multibyte content** (same approach in `EvoGit.Sandbox.Helpers.truncate_output/2` and `read_truncated/3`).
- No third way to express an extra root: new code goes through `EvoGit.Core.LinkedRoot.for_task/2` instead of reading `foreign_repos` directly.
- `EvoGit.Core.Workspace` stays PURE and TOTAL: no filesystem/process access and no VCT server call (only the process-free `EvoGit.VCT.Table.workspace_point?/1`), and a workspace run is identified by the `:workspace` task opt alone.
- `PhyloGraphNode`: `base_commit` is immutable after creation; only `current_commit` advances.
- All `ContextNode` paths use `"./"` convention; `hierarchy_nodes/3` rejects absolute and raw `..`-prefixed inputs (`normalize_relpath/1` raises on absolute, `load/2,3` does neither).
- File names mirror module names (`context_node.ex` → `ContextNode`).
- `ForeignRepo.id` is an **opaque string** with NO slugification or validation inside this module (`new/3` only requires `is_binary(id)`; `normalize/1` additionally rejects nil/empty) — only the literal `"primary"` is special (`primary_id/0`, `primary?/1`, `ContextNode`'s `repo_id: "primary"` default). Ids are supplied at the edges: `genesis.toml` `[foreign_repos.<id>]` uses the TOML **table key verbatim** (`ProjectConfig.build_foreign_repo/2`, project_config.ex:309-326), and a task `:foreign_repos` entry is supplied whole by the calling data-plane client; neither path slugifies.
- `ForeignRepo` has NO `name` and NO `path` field: the struct is exactly `%{id, root, description, writable, base_sha}` (`path`/`:path` is accepted only as a `normalize/1` fallback key for `root`).
- `normalize_path/2`'s prefix check is **byte-based**: the separator probe passes `byte_size(root)` into `Platform.path_next_is_separator?/2`, which compares the BYTE at that offset — never mix a byte offset with a grapheme-indexed helper (`String.at/2`), which silently mis-resolves any repo root containing multi-byte UTF-8.
- `normalize/1` funnels through `new/3`, so it EXPANDS the root (`Platform.safe_expand/1`) — normalizing a STRING-keyed persisted map re-resolves `root` locally; a remote-node repo root must not be passed through local expansion (callers needing raw remote roots build the struct directly — see `EvoDashWeb.ProjectsLive.ProjectFlow.build_foreign_repo/4`).
- **Nothing in this directory normalizes the task-result `repos` map** (`%{repo_id => %{"commit_sha", "branch_name"}}` from `EvoGit.Runtime.Helpers.merge_and_report/3,4`, string-keyed after the Codec round trip since `Codec.decode_result` does not atomize `"repos"`). Defensive reads of it live elsewhere: `EvoGit.TaskRegistry.PrevTaskRepos` (`prev_repos_map/1`, `repo_commit_sha/2` — merge/resume contexts) and the dashboard's `ReviewLive.LoadData.build_review_repos/7` + `ProjectFlow.repos_from_task_data/2`.

<!-- genesis:local -->

### Context-Tree Render Format (what reaches the agent prompt)
`build_context/2,3` (`context_node.ex`) is the ONLY function that turns the context tree into prompt text; the 2-arity form delegates to `build_context/3` with `[]`.
Its caller is `EvoGit.Agent.ContextBuilder.build_dynamic_context/1` (`agent/context_builder.ex:45`, reached from `build_context_block/1`), which `EvoGit.Agent.Session.Setup.build_initial_state/3` invokes from the session's `:start` event via `ContextBuilder.build_initial_messages/4` — injecting the string into the agent's first-user `<context>` block.
Output = `"# Context Tree\n" <> <rendered stages joined by "\n\n"> <> "\n\n" <> <location_info>`, or just `location_info` when NO stage renders (`context_node.ex:275-281`).
Stages are, in order, the VCT GLOBAL context first (`global_stage/1`) and then the in-repo directory chain (`in_repo_stage/3`).
The global stage is read from `EvoGit.VCT.global_context()` (`<data_dir>/vct/CONTEXT.md`, `""` when absent or when the VCT server is unreachable) and is ALWAYS labelled with the literal `File: global/CONTEXT.md` — never an OS path, never `"/"`, never the file's `vct:///` URL.
In-repo stages use RELATIVE paths ONLY: header is the literal `File: ./CONTEXT.md` for the root node, else `File: #{Path.join(node.path, "CONTEXT.md")}` (e.g. `File: ./lib/CONTEXT.md`); `node.repo` and `node.vct_path` are NEVER rendered here — no absolute OS path and no `vct:///` URL ever appears as a CONTEXT.md file label.
A stage whose selected text is absent or blank is SKIPPED (`render_stage/4` → `nil`, `List.wrap(nil)` → `[]`), so no empty fenced code block is ever emitted — blankness is judged AFTER scope selection AND after `EvoGit.Skills.strip_front_matter/1` (so a front-matter-only stage still never renders).
`build_context/2` calls `hierarchy_nodes/2`, never `/3`, so every node it builds carries `repo_id: "primary"` — the multi-repo repo_id plays no part in prompt rendering.
`location_info/4` is where the ABSOLUTE path appears: for a NON-virtual task with no `:vct_point` it emits the four original lines byte-for-byte (`Current Repository (worktree): '#{repo_path}'` interpolating the raw 2nd argument, `Current Assigned Node: '#{relative_path}'` with the raw 1st argument, then the fixed-path and isolated-worktree lines), and it renders as ONE `location_info` list of lines joined by `"\n"` so that identity holds.
A `:vct_point` on a non-virtual task inserts ONE `VCT point: '<point>'` line after the worktree line; `virtual: true` instead replaces the worktree claim with a `Current Repository (VCT virtual node)` line naming the node's physical path, a `VCT point: '<point>'. The bytes live at the physical path …` line (omitted when the point is `nil`), and shared-virtual-node wording for the subagent line.
No stage label and no location line ever renders a `vct:///` URL as a CONTEXT.md file path.
So the agent's first prompt ALWAYS carries the absolute repo/worktree path; the assigned node is rendered as the caller's relative `./...` path in the success path, and a contextless tree still yields that location block (no `# Context Tree` header).
`repo_path` at this call site = `Process.get(:repo_path)` = the agent's WORKTREE path (installed by `EvoGit.Agent.Session.Setup.bind_worktree/2` + `install_process_context/3` in `agent/session/setup.ex`, read at `agent/tool_dispatch.ex:916`), NOT the repo root.
On the `{:error, _}` path `build_dynamic_context/1` returns `"Current Path: '#{state.node_path}'."` (no repo path at all).
`ContextNode.load/2,3` (`context_node.ex:104-122`) sets `path: normalize_relpath(relative_path)` (canonical relative `./...`), `repo: repo_path` VERBATIM (absolute when the caller passes an absolute root — all runtime callers do: `runtime/genesis.ex:219`, `runtime/evolution.ex:97`, `runtime/skill_extraction.ex:21`, `runtime/self_reflective.ex:78`) and `vct_path: EvoGit.VCT.vct_path_for(repo_path, normalized_path)` — but `build_context/2` receives `repo_path` as a SEPARATE argument, not via `node.repo`.
`hierarchy_nodes/3` does NOT call `load/3` per level: it builds the syntactic chain, issues ONE `EvoGit.VCT.vct_paths_for/2` call for it and assembles the same `%__MODULE__{}` structs directly (index-paired, `nil`-padded), so a chain of N levels costs ONE VCT read instead of N — `vct_path` is the only field that degrades when that read cannot answer.

## Known Issues

- **`normalize_relpath/1` is lossy for path traversal**: it trims separators and prefixes `"./"` but never collapses `".."`/`"."` segments, so `"a/../../b"` normalizes to `"./a/../../b"` and `build_context/2` then expands it OUTSIDE the repo when reading CONTEXT.md files; the only `..` rejection lives in `hierarchy_nodes/3` and is a raw-prefix check.
