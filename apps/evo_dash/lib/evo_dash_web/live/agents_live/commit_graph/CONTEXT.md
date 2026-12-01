# Commit-Graph (Temporal View) Subsystem

## Intent

The temporal half of the Agents page: `../commit_graph_state.ex` (`CommitGraphState`, the page-state assigns and the ONE fetch spawn), `../commit_graph_refresh.ex` (`fingerprint/1`, `fetch_result/3`, `merge_repo_graph/5`, `limit/0` = 100), the parent builder `../commit_graph.ex` (~1 213 lines, ~437 lines of `@moduledoc` that IS the pinned output contract) and these pure layout internals — `Interleave` (cycle-safe topological layers, no-op stubs, global row/lane layout), `Fold` (per-lane hidden runs, `:gap` nodes, the alias map) and `Edges` (edges over the final visible set).
The page-level switch, the always-available view pair and the workspace/legacy task rules live in `../CONTEXT.md` §Left-Panel View Switcher & Commit-History; the DOM and the single `.cg-scroll` scroller belong to the renderer (`../../../components/agents_components/CONTEXT.md`) and to the page's flex chain (`../CONTEXT.md` §Commit view markup).
Everything here is pure or runs in an `EvoDash.TaskSupervisor` child — no git RPC on the LiveView process, no `try/rescue` (an EXIT becomes an error VALUE through `EvoDash.SafeCall.run/1`), and no polling.

## Page State & Fetch Contract

- Assigns: `@commit_graph` (`[repo_view]`), `@commit_graph_raw` (`%{repo_key => %{commits:, refs:, truncated:}}`), `@commit_graph_loading`/`_error`/`_loaded`, `@commit_graph_seq` (never reset), `@commit_graph_fingerprint`, `@commit_graph_fetched_at`, `@commit_graph_tick_scheduled`, `@commit_fold_expanded` (per-node `MapSet` of expanded fold keys), `@retained_agents`.
- Loading is inert unless `:left_view == :commits` and while the scoped task is loading/missing/errored, so a tree-only session never issues a git RPC.
- **Fingerprint gate** — a NON-forced `maybe_load/2` compares `CommitGraphRefresh.fingerprint/1` over `commit_graph_agents/1` with `@commit_graph_fingerprint`: unchanged and non-empty skips rebuild AND refetch, changed/nil rebuilds from `@commit_graph_raw` + the merged agent set and refetches; `force: true` (first activation, tick, view re-switch), the initial load and an in-flight fetch bypass it, and selection needs neither because markers derive from `selected_id` at render time.
- `commit_graph_agents/1` is the ONE agent set: `@agents` MERGED with `Map.values(@retained_agents)`, de-duplicated by `id` (live wins); the TREE still renders `@agents` only.
- `commit_graph_groups/1` groups eligible agents (`repo_root`, `base_commit`, `current_commit`, `task_id` all binaries) by `{repo_key (= repo_root), task_id}` — ONE read per member repo of a workspace task — with `live_tips` = de-duplicated `current_commit`s of NON-ended agents only; empty groups mark the view loaded with an empty graph.
- `spawn_commit_graph_fetch/2` calls the runner ONCE per group through `CommitGraphRefresh.fetch_result/3` (limit 100) and sends `{:commit_graph_loaded, scope, seq, result}`; seam `:agents_commit_graph_runner` (arity 5, default `&EvoDash.NodeContext.list_task_commit_graph/5`, the durable TASK-SCOPED RPC) resolves at spawn time and the call runs inside `SafeCall.run/1` (an EXIT → `{:error, :commit_graph_fetch_failed}`).
- **PARTIAL SUCCESS** — a reply other than `{:ok, %{commits: list}}` drops only THAT group, so one failing git RPC never blanks the page; `{:error, reason}` only when EVERY group failed, carrying the LAST failure as `{:commit_graph_repo_failed, {repo_key, task_id}, reply}`, while `raw_by_repo` unions groups sharing a `repo_key` via `CommitGraphRefresh.merge_repo_graph/5` (commits de-duped by `:sha`, `refs` unioned, `truncated` OR-unioned).
- **Throttle** — a refetch inside the minimum interval (1000 ms, `:agents_live_commit_graph_tick_ms` read at call time) is skipped and arms ONE one-shot `:commit_graph_tick` (never a repeating poll) whose `tick/1` retries with `force: true`; triggers are `AgentMerge.apply_result/2` and a `flush/1` answering `:refresh`, each running ONE `maybe_load(socket, [])`.
- **Base de-duplication** — the task-scoped fetch INCLUDES the base commit, so no second `:base` node is synthesized for a fetched sha; a fetched commit equal to an agent `base_commit` stays a NORMAL `:commit` node.
- The per-group limit is FLAGGED as data (`truncated: boolean`, surfaced as `repo_view.truncated`); the renderer has no "+N more" indicator, older commits simply stop appearing.
- `toggle_fold/2`/`expand_all/1`/`collapse_all/1` rebuild the pure model IN-PROCESS from `@commit_graph_raw` — no git RPC, no fetch spawn, no throttle/fingerprint consultation.
- `switch_left_view/2` accepts only the `"tree"`/`"commits"` literals (no atom conversion) and `maybe_load/2` admits `force: true` on re-entry to `:commits`.

### Retained ended agents (in-session)

The core deletes an agent's ETS rows (and its branch) on recycle, which would remove its lane and START/END markers; `@retained_agents` (`%{agent_id => agent_map}`) is the in-session remedy — committed agents only, NOT durable.

- An entry is the last-known agent map with `ended: true` added; the parent's `apply_agent_removed/2` captures the removed row there and KEEPS `selected_agent_id` pointing at it (the graph annotation persists while the panel shows "Agent not found").
- The parent's `apply_result/2` moves ids absent from the fresh list (but present in `@agents`/`@retained_agents`) there marked `ended: true` and DROPS ids that reappear live; nothing is mass-retained on the first apply or after a node switch, and `merge_registered_agent/3` deletes the id.
- `CommitGraph.build/2` reports `ended` on the `agents` entry; retention contributes entries and grouping (an all-ended group is still fetched with empty `live_tips`, recovering the task from its durable refs) but never tips.

## View Model

Total: non-map input degrades to empty nodes/edges/agents, never raises, no try/rescue.

| Module | Contract |
|--------|----------|
| `CommitGraph` (parent) | `build/2` (collapsed) and `build/3` (3rd arg = expanded fold keys, a `MapSet`/list of binaries; any other shape = collapsed) return one `repo_view` per repo group, sorted by `{repo_name, repo_dom_id}`; `fold_keys/2` lists every fold key; `grouping_key/1` (`repo_root || repo_id`) and `repo_display_name/1` are shared with `TreeView`. |
| `Interleave` | `layers/1` (`sha → L` over FETCHED commits), `noop_stubs/4` (one stub per NO-OP child), `layout/3` (owner → lane, then the global `{L, date_unix, sha}` sort and `row` numbering). |
| `Fold` | `plan/3` (per-lane hidden runs), `keys/1` (fold keys), `fold/3` (anchor-only projection, `:gap` synthesis, alias map). |
| `Edges` | `derive/1` (commit and agent-level edges over the final visible node set). |

- **Nodes** — every fetched commit de-duplicated by sha, PLUS one `kind: :base` node per agent `base_commit` absent from the fetch, PLUS one `kind: :noop` stub per child with an empty progress path; keys `%{sha, short_sha, message, author_name, date, refs, row, column, depth, kind, owner_id, start_ids, end_ids}` where `row` is the unique top→bottom position, `column`/`depth` the owner's lane/depth (0 unowned), and `start_ids`/`end_ids` the agents forking from / tipping at the sha.
- **Rows** — a cycle-safe topological LAYER over PRESENT parents (`L = 0` with none, else `max(L(parent)) + 1`; memoized DFS with a `visiting` set); rows sort ascending `{L, date_unix, sha}`, parents strictly above children.
- **Lanes (one per agent)** — a subtree-contiguous pre-order from the ROOTS (nil `parent_id`, or one matching no agent of the group), unreachable agents appended as fallback roots; lane = the index, SHIFTED RIGHT BY 1 when the repo has ≥1 unowned node, so lane 0 is NEUTRAL.
- **Ownership** — a first-parent walk from `current_commit` backwards stopping WITHOUT collecting at a non-binary sha, `base_commit`, an already-seen sha or a sha absent from the fetch; the deepest path agent wins (ties: smallest index), a commit on NO path inherits the owner of the commit it is the FIRST parent of, else is UNOWNED; a base node belongs to the shallowest agent forked from it, a stub to its child.
- **Edges** — `%{from_sha, to_sha, from_column, from_row, to_column, to_row, kind, owner_id}`, `to_sha` never nil. Commit edges: `:parent` for the FIRST present parent, `:merge` for every other, identical pairs de-duplicated, DROPPED when the unordered sha pair matches an agent-level edge. Agent-level edges (child C, parent P in the group): `:spawn` dashed from `C.base_commit` to C's OLDEST progress-path commit (or stub); `:merge_back` dashed from C's tip (or stub) into P's lane, landing on the TOPMOST P-owned node strictly BELOW the source, else the NEAREST P-owned node ABOVE, else DROPPED — NEVER a mid-air stub, never `to_sha: nil`, never on the source's own row. `edges` = commit ++ agent.
- **`agents`** — one entry per agent in lane order: `%{agent_id, task_local_id, status, depth, lane, parent_id (raw), color, start_sha, end_sha, ended}`.
- **Folding — COLLAPSED BY DEFAULT** — `Fold` keeps only structural ANCHORS visible: the lane owner's START and END, any node in a `start_ids`/`end_ids`, every node carrying `refs`, every `:base`/`:noop` stub and every unowned neutral-lane node. A maximal run of hidden interior commits on ONE lane folds only at length ≥ 2 into EXACTLY ONE `kind: :gap` node (`sha: "gap-" <> fold_key`, blank text fields, the run owner's `column`/`depth`, plus `fold_key`/`hidden_count`/`expanded`) present in BOTH states; it takes the run head's row slot, so visible rows re-index `0..n-1`, and a lone hidden commit stays a real `:commit` row (never hidden, never aliased). `fold_key = "<agent_key>|<above_key>|<below_key>"` with the nearest VISIBLE same-lane anchor shas and `"^"`/`"$"` sentinels, stable while the commit set is unchanged. ONE alias map (hidden sha → its gap sha) covers commit AND agent-level edges; an edge whose endpoints alias to the same node is dropped. `repo_view.fold_count` counts runs (expanded or not) and an unknown/stale key is ignored.
- **Depth hue (verbatim)** — `color = EvoDashWeb.ThemeColor.hsl_to_hex(hue, 70, 54)` with `hue = Integer.mod(round(depth * 137.508) + 265, 360)`; depth 0 = `#7c38dc`; non-integer/nil/negative → 0.
- **Output shape** — `%{repo_key, repo_dom_id, repo_name, node_count, edge_count, row_count, column_count, truncated, fold_count, nodes, edges, agents}`, `row_count == node_count`, `nodes` sorted by `row`, `repo_dom_id` the stable DOM id.

## Constraints

- Pure and total: no I/O, no `try/rescue`, no process or `Task` spawn, no ETS — a fold toggle rebuilds the whole model in-process.
- The depth hue formula, the lane-0 neutrality, the `:gap` sha shape and the `fold_key` layout are pinned output contract; `test/evo_dash_web/live/agents_live/commit_graph_test.exs` holds them.
- `commit_graph.ex`'s `@moduledoc` IS the pinned contract — extract into this directory rather than trimming it.
