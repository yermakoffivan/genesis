# TaskDetail — Lazy Card Detail & Paged Archive

## Intent
`EvoDashWeb.TasksLive.TaskDetail` (`tasks_live/task_detail.ex`) is the SINGLE owner of the Tasks page's `:task_details` cache and its `:task_detail_seq` stale-guard.
Nothing is fetched at mount or on page load: an entry exists only once the user expands a card, and the archive is fetched only after an explicit disclosure.
Every fetch runs in one supervised `EvoDash.TaskSupervisor` child behind `EvoDash.SafeCall.run/1` and always reports back, so a loading state can never wedge.

## Entry shape
- `:task_details` maps `task_id => %{state: :loading | :ok | :error, task: %EvoGit.TaskInfo{} | nil, error: term() | nil, seq: pos_integer(), archive: nil | archive_envelope}`; `task` is meaningful only when `:ok` and `error` only when `:error`.
- The archive envelope is `%{state:, entries: [map()], total:, server_total:, dropped:, exhausted?:, next_offset:, loading_more?:, more_error:, error:, seq:, agent_results: %{agent_id => %{state:, entry:, error:}}}`.
- `entries` holds the pages read so far, bounded by `EvoDashWeb.ArchiveHelpers.retain_window/2,3` at `ArchiveHelpers.max_retained/0` (500 = five 100-entry pages), keeping the NEWEST and accumulating evicted rows in `dropped`.
- `total`/`server_total` are OPTIONAL inputs, so a page read may stop returning a per-page `COUNT(*)` and the fold stays total; `server_total` feeds the label only, the effective `total` drives paging.
- A SHORT page (`length(page_entries) < 100`, empty included) sets `exhausted?: true` and clamps `total` to `dropped + length(entries)`, so a stale server count can never keep the pager alive; a full page sets `total = max(fetched, server_total || 0)`.
- The single pager predicate is `not exhausted? and ArchiveHelpers.more_pages?(length(entries), dropped, total) and not loading_more?` — never `length(entries) < total`, which is wrong once rows are evicted.
- The detail entry and its nested archive entry carry their OWN seq from the same monotonic counter, so a detail refetch never invalidates a landed archive (and vice versa); an append keeps the archive's seq and is identified by `next_offset` (the cumulative count of RAW rows fetched).

## Reads & seams
| read | returns | seam (resolved at spawn time) | default |
|------|---------|-------------------------------|---------|
| lite detail | `%EvoGit.TaskInfo{}` with `archive_metadata: nil` and no `:archive_records` | `:tasks_task_detail_runner` (2-arity) | `EvoDash.NodeContext.get_task_lite/2` |
| archive PAGE | `%{entries: [map()]}` plus an OPTIONAL `total`, requested `limit: 100, offset: <page>, include_results: false` | `:tasks_task_archive_runner` (3-arity) | `EvoDash.NodeContext.list_task_archives/3` |
| one agent's entry | that entry map INCLUDING its `"result"` (`nil` when absent) | `:tasks_task_archive_agent_runner` (3-arity) | `EvoDash.NodeContext.get_agent_archive/3` |

- Messages: `{:task_detail_loaded, seq, node, task_id, result}`, `{:task_archive_loaded, seq, node, task_id, result}` and `{:task_archive_agent_loaded, seq, node, task_id, agent_id, result}`; results arrive only from those three (no polling).

## Guards & folds
- `apply_detail/5`, `apply_archive/5` and `apply_archive_agent/6` drop a result unless the message's node equals `socket.assigns.current_node`, the entry still exists and the entry's (archive) seq equals the message's seq; `apply_archive_agent/6` also requires the agent to still be tracked in `agent_results`.
- Detail: a `%EvoGit.TaskInfo{}` → `:ok`; `nil` (the task vanished between page load and expand) → `:error` with `:not_found`; `{:error, reason}` (a SafeCall-captured exit included) → `:error`; any other shape → `:error`.
- Archive FIRST page: `{:ok, %{entries: list}}` (with or without a `total`) → `:ok`, where the empty list is a valid "this task archived nothing"; errors and other shapes → `:error` (Retry → `load_archive/2`).
- APPEND (`loading_more?: true`): success merges the page deduped by `agent_id` in order, advances `next_offset` by the raw rows fetched and refreshes `dropped`/`exhausted?`/`server_total`/`total`; failure keeps the loaded page, clears `loading_more?` and records `more_error` (Retry → `load_more_archive/2`).
- Per-agent: an entry map caches `%{state: :ok, entry: entry}` AND folds it into `entries` via `ArchiveHelpers.merge_entry/2`; `nil`, an error or anything else → `%{state: :error, error: reason}`.

## Public API (total — a missing assign reads as an empty cache)
- `toggle/2` — collapse drops the id from `:expanded_task_ids` but keeps the cached entry (a re-expand renders instantly); open adds the id and `ensure/2`s.
- `ensure/2` — fetch when no entry exists; an entry in ANY state (including `:error`) is a no-op, so it is both the cache guard and the in-flight guard.
- `retry/2` — drop the entry, then `ensure/2` (backs the error strip's Retry).
- `load_archive/2` — no-op unless the detail entry is `:ok`; fetches the FIRST page when `archive` is `nil` or an `:error` archive, never while `:loading`/`:ok`.
- `load_more_archive/2` — no-op unless the archive is `:ok` and the pager predicate is true.
- `load_agent_result/3` — no-op unless the archive is `:ok`; per-agent guard (`:loading`/`:ok` left alone, `:error` refetched); never called on render.
- `invalidate/2` — drop the entry (archive and every cached agent result with it) and immediately `ensure/2` again while the card is still expanded, so an open card shows the loading state and then the fresh detail instead of blanking; this is the ONLY archive invalidation path.
- `prune/2` — keep only entries whose id is on the freshly landed page, so the cache never exceeds ONE page; `ensure_expanded/2` then refetches every still-expanded row on that page.

## Wiring in the page
- `toggle_task_details` → `toggle/2` (ensure ONLY when OPENING); `retry_task_detail` → `retry/2`; `load_task_archive` → `load_archive/2`; `load_more_task_archive` → `load_more_archive/2`; `load_task_archive_agent_result` → `load_agent_result/3` — each followed by the page's `refresh_stream_row/2`, because a stream row is not re-rendered by a plain assign change.
- A node-matching `{:task_updated, ...}`/`{:task_deleted, ...}` invalidates that id BEFORE the event is forwarded to `NodeAware.handle_task_info/2`; every landed page load runs `prune/2` then `ensure_expanded/2`, and a node-context change resets the cache to `%{}`.
- The card receives `detail={Map.get(@task_details, task.id)}`: `nil`/`:loading` render `#task-<id>-detail-loading` ("Loading task details…") and `:error` renders the retry-able `#task-<id>-detail-error` strip ("Could not load task details." + Retry → `retry_task_detail`).
- Heavy sections (Agent Message, Token & Cost Usage, Execution Logs, archive) read `detail.task`; the Agents Spawned tile reads the summary's `agent_count`/`model_id`; the expanded structured-failure block reads the summary `error` and renders even while the detail loads.

## Archive disclosure states
- The archive section appears only when the detail is `:ok` AND (`opts[:archive]` is truthy OR an envelope exists); a "Show archive" button (`load_task_archive`) plus the hint "The archive loads on demand." comes first.
- `:loading` spinner → `:ok` rendered through `ArchiveComponents.archive_details` (count/range label, tree, "Load more" while the pager predicate holds, per-agent "Show result") → `:ok` with `[]` ("No archived agents for this task.") → `:error` strip ("Could not load the task archive.") whose Retry re-fires `load_task_archive`.
- An append failure is INLINE and non-destructive ("Could not load more archive pages." + Retry → `load_more_task_archive`); each agent's `"result"` is fetched only on "Show result" and rendered capped through `Helpers.blob_preview/2`.

## Constraints
- Never fetch a detail, an archive page or an agent result at mount, on page load or on render — only from the five public entry points above.
- Keep every fetch exit-safe and off the socket; never call `EvoDash.NodeContext` directly from this module.
- A `:loading`, `:error` or `nil` detail must always be renderable (placeholder or retry-able strip), never a stuck spinner and never a crash.
- Never let the cache exceed one page, and never merge the `:task_detail_seq` counter with the page-load or sidebar counters.
