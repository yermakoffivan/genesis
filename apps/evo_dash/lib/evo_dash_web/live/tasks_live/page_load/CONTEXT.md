# PageLoad — Async Page-Load Contract

## Intent
`EvoDashWeb.TasksLive.PageLoad` (`tasks_live/page_load.ex`) is the Tasks page's ONLY page-load path: ONE supervised `EvoDash.TaskSupervisor` task loads one page of the 18-key task SUMMARY projection plus the distinct project paths and the node's idle interactive sessions, then reports `{:tasks_page_loaded, seq, node, result}` to the LiveView.
It also owns the filter vocabulary and the single post-load choke point that turns loaded rows into the displayed list.
The LiveView never fetches a page inline: a store or cross-node read can take seconds or EXIT the caller, so every load runs off-process inside `EvoDash.SafeCall.run/1`.

## API Surface
- `start/3` — the only writer of the monotonic `:page_load_seq`; it syncs the scope, and on a connected socket bumps the seq, records `page_load_scope`, optionally sets `:tasks_loading` and hands the spawn to the `:tasks_page_load_hook` seam whose inner fun calls `run/6`; an unconnected socket only clears the pending-History flag.
- `load/4` — the ONLY store-facing function: ONE `EvoDash.NodeContext.list_tasks_page/2` read (`limit: page_size`, `offset: (requested_page - 1) * page_size`, the current filters) plus `get_unique_paths/1` and `list_awaiting_input/1`, answering `%{tasks:, current_page:, total_count:, total_pages:, project_paths:, awaiting_sessions: %{task_id => agent_id}}`.
- The focused clause `load(node, _, _, focused_task: id, pending_remote: pending?)` runs ONE `get_task_lite/2` read instead (one row, page 1/1, no project paths, sessions limited to that id) and returns an empty page without reading anything when the target is not serving the focus.
- `run/6` — resolves `:tasks_page_load_runner` (4-arity, default `&load/4`) INSIDE the spawned child, wraps it in `EvoDash.SafeCall.run/1` and ALWAYS sends exactly one `{:tasks_page_loaded, seq, node, result}`; the result is `{:ok, map} | {:error, reason}` where the reason is a VALUE (an exit becomes `{:exit, reason}`), never a crash.
- `settle/4` — answers `:stale` unless the seq equals `:page_load_seq`, the message node equals the viewed BEAM node and `page_load_scope` still equals `scope/1`; only `{:ok, socket}` may proceed to the page-result fold.
- `scope/1` — `{target_id, beam_node, focused_task_id, serving_focus?}`, where a local view is never the fallback for an unresolved remote request and a remote target must be connected and advertise that exact BEAM name.
- `sync_scope/1` — clears request ownership, the pending-History flag and the project/title when that identity or the target's availability changed, while retaining confirmed metadata within the same scope.
- `filters/1` — the SQL keyword `[status:, project_path:, review_status:, search:, session_mode:]` for the current assigns, with `needs_review` rewritten to `status: "all"` plus `review_status: "pending"`.
- `needs_review_filter?/1` — the ONE predicate recognizing the derived `needs_review` filter value.
- `review_status_filter/1` — gives the status filter PRECEDENCE: `"pending"` while `needs_review` is active, otherwise the separate review select passes through.
- `total_pages/2` — `max(1, ceil(total_count / page_size))`.
- `visible_tasks/2,3` — the ONE post-load choke point: hides `:reflect` rows unless the reveal toggle is on (a row whose `session_mode` is `"interactive"` is never hidden), then drops every row carrying a `review_status` while the status filter is `needs_review`.

## Filter & paging semantics
- Every filter is a SQL predicate in the core's shared WHERE builder (`EvoGit.Store.Operations.Filters.where_filters/2`), so ONE read serves every combination and its `count(*) OVER ()` reports the FILTERED total — no in-memory pagination and no post-load scan.
- `session_mode` normalizes to `"oneshot"`/`"interactive"` (anything else means no clause); `"oneshot"` also matches a stored NULL and a legacy blank cell.
- The status values are the persisted status TEXT and compare by exact equality; `all` adds no status clause.
- `needs_review` is not a stored status: it translates to `status = "all"` plus `review_status: "pending"`, which the store expands to the composite `status = 'completed' AND review_status IS NULL AND branch_name IS NOT NULL`, so a completed task without a branch can never appear in that queue.
- The store CLAMPS an out-of-range offset onto the LAST page and returns that page with the full filtered `total`, so an out-of-range page needs NO second fetch and `current_page` is clamped to the same range.
- `visible_tasks/3` cannot narrow the SQL further (the WHERE builder is owned by the read-only sibling app), so it is total over every row shape: an absent, nil, blank or unreadable `review_status` counts as "no decision" and a non-map row is kept rather than raising.
- Deferring the `:reflect` hiding and the review exactness to this choke point keeps `@total_count`/`@total_pages` SQL-truthful even when rows are dropped — an accepted trade-off, like the reflect toggle itself.

## Focused load & History scope ownership
- `start/3` sets `:workbench_history_scope_pending?` only for a connected focused lookup on a serving node whose project path is not yet known, independent of the list loading/refreshing flags; unscoped loads, static renders, unavailable targets, known-path refreshes and failed starts never set it.
- `settle/4` clears pending for every accepted outcome, projects path/title from the matching focused row, clears them on a successful missing result and keeps confirmed same-scope metadata on a refresh error.
- A start failure is reported as its own `{:tasks_page_loaded, seq, node, {:error, reason}}` message, so the page's failure handling (and its Retry) covers a loader that never spawned.

## Seams
- `:tasks_page_load_hook` — 1-arity spawn wrapper, default identity, resolved at spawn time so a test can count spawns.
- `:tasks_page_load_runner` — 4-arity page-load function, default `&load/4`, resolved INSIDE `run/6`, so a test can inject an exiting loader and prove the LiveView survives with its loading flag cleared.

## Constraints
- Never fetch a page inline in the LiveView and never bypass `start/3`: every page load (connected mount, `push_patch`, filter/search/toggle, `retry_load`, post-mutation reload, debounced PubSub reload) goes through it.
- Keep the load connected-gated; the disconnected static render assigns `:tasks_loading, true` instead of spawning.
- Keep `:page_load_seq` and `:page_load_scope` the module's only stale-guard writes; the sidebar's `:tasks_load_seq` and `TaskDetail`'s `:task_detail_seq` are independent counters.
- Rows must stay the 18-key summary projection; heavy `result`/`usage`/`logs`/`archive` blobs never ride a page load.
