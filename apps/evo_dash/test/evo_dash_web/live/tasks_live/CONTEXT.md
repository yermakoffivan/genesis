# Test Directory — TasksLive support units

## Intent

Pure unit tests for the Tasks page's support modules, mirroring `apps/evo_dash/lib/evo_dash_web/live/tasks_live/`.
`virtual_node_paths_test.exs` (12 tests, `async: true`, no Phoenix) is the VCT virtual-node physical-path cache unit suite: it hands the module a bare `%{assigns: …}` socket and never mounts a page or touches a store.
The page-level Tasks contracts (virtual-node card path, page pause refusal, `action_busy`, filters, archives) live in the sibling `../tasks_live_test.exs`, not here.
App-wide async/wait rules: `apps/evo_dash/test/CONTEXT.md`; live-page cross-suite mechanics: `../CONTEXT.md`.

## API Surface — `EvoDashWeb.TasksLive.VirtualNodePaths` coverage

Fixtures: `@point "vct:///workspaces/demo"` / `@other "vct:///workspaces/other"`; entries are `%{state: :loading | :ok | :error, path: binary | nil, seq:, node:}`.
The `drain_lookups/0` helper receives every tagged `{{:virtual_node_path, point, seq, node}, result}` from spawned lookups and ends on a bounded 200 ms tail wait.

- `maybe_start/2` — one `:loading` entry per DISTINCT point, seq bumped once per spawned request, both tasks on one point collapse to one entry.
  - Task shapes that seed: `opts: [virtual_node: true, vct_point: point]`.
  - Task shapes that contribute NOTHING: `virtual_node: true` without a binary point; a `vct_point` WITHOUT `virtual_node: true` (a VCT-point project is not a virtual node); a missing `opts`; a non-list opts; `nil`/atoms.
  - A point already cached — `:loading`, `:ok` OR `:error` — is skipped and the seq is not bumped (a failed lookup is not retried until a node switch).
  - A nil/empty/`:garbage`/map task list seeds nothing.
- `apply_result/5` — applies only when the cached entry's `seq` AND its stored `node` match the result AND the reported node equals the page's `current_node`; a stale node, a stale seq, an uncached/nil/garbage point or an assign-less socket is returned unchanged.
  - Success shape is `{:ok, {:ok, path}}` with a nonblank binary path, keeping the entry's own seq/node.
  - Every other shape maps to `:error` with nil path: `{:ok, {:error, :vct_unavailable | :invalid_point}}`, `{:error, {:exit, _}}`, `{:error, {:exception, _}}`, a blank or non-binary `{:ok, {:ok, _}}`, `{:ok, :garbage}`, `:garbage`, `nil`.
- `path/2` — the binary only for an `:ok` entry with a nonblank binary path; nil for `:loading`/`:error`, a missing point, a nil point, a garbled cache, a garbage entry or a non-binary path.
- `reset/0` — `%{}` (the page's node-switch reset).

## Constraints

- The cache is keyed by the POINT alone; the node is carried per entry only for the stale guard, so a remote node's path can never leak into a local view.
- The lookup is `EvoDash.NodeContext.call_remote(node, EvoGit.VCT, :physical_path, [point])` started through `EvoDash.SafeCall.start/3`; the suite asserts only the tagged result, never the transport.
- A `SafeCall.start/3` refusal settles the entry as `:error` immediately in the module — this branch is NOT exercised by any test in this node; neither is the `handle_result/2` stream re-emit (`refresh_rows/2` filters rows by `VirtualNodeFacts.vct_point/1 == point`).
- The suite never reads task results, `repos`, `commit_sha` or `branch_name`, and contains no `foreign_repos`/`ForeignRepo` reference — the per-repo result model is invisible at this node.
- The fixture contract depends on `EvoDashWeb.VirtualNodeFacts.virtual_node?/1` (opts `:virtual_node == true`) and `vct_point/1` (nonblank binary `:vct_point`), so a change to what identifies a workspace-backed task changes this suite's seeding expectations.

## Routing Table

No child directories.
