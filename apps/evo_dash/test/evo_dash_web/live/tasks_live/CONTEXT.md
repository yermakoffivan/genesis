# Test Directory — TasksLive support units

## Intent

This directory holds NO suite of its own: the Tasks page's support modules (`page_load.ex`, `task_detail.ex`, `session.ex`, `pause.ex`) are covered by the mounted page suite `../tasks_live_test.exs`, and this contract is that suite's home.
`pause.ex` owns the workspace-run pause refusal (a workspace run is never pausable), pinned through the page's modal-open and confirm paths, not in a unit suite here.
The page's `action_busy` map, filters, archives, card detail and cancel/force-kill/close-session modals are all pinned in that same page suite.
App-wide async/wait rules: `apps/evo_dash/test/CONTEXT.md`; live-page cross-suite mechanics: `../CONTEXT.md`.

## Mounted page suite (`../tasks_live_test.exs`, one sync module)

The suite covers cross-project task list search/filter, pagination, the cancel/force-kill/close-session modals, `:cancelling` display, debounced reloads, exit-safe page loads, lazy per-card detail + paged archive and the server-side `session_mode` filter.
The point→physical-path read lives on the projects side, not here: `../projects_live/physical_path_test.exs` covers `PhysicalPath.active_point/1` and its `handle_result/5` node+point+generation stale guard.
Its "task result repos dimension" describe pins the per-member RESULT rendering: the workspace ROSTER is known from the SUMMARY row alone (the `:workspace` opt's ordered members as bare name chips — never a sha, never a claimed "no changes"), the collapsed card shows each member's sha once the lazy detail has landed, and the detail's STRING-keyed `repos` map is the only outcome source (`"primary"` always present, nil `branch_name` = no changes) while a legacy result without `repos` renders unchanged.
The workspace-run describes pin a workspace card naming the roster and a pause refused at BOTH the modal-open and the confirm step with its own flash (no core call, no `action_busy` marker), while a legacy `:virtual_node` row still refuses pause with no read-only wording.
The pause modal body is the only place the "task freezes all of its agents" / "whole task tree" / "including its subagents" copy is asserted.

### Exit-safe page load and error UI

`:tasks_page_load_runner` is a 4-arity `(node, page, page_size, filters)` fun resolved inside `PageLoad.run/6`; `{:tasks_page_loaded, seq, node, result}` is ALWAYS sent, so a runner that exits or raises leaves the LiveView alive with `tasks_loading == false` and `tasks_error != nil`.
`:tasks_page_load_hook` (`install_page_load_hook/0`) observes every spawn, and `:page_load_seq` is bumped only by `start_async_page_load/3` (the hook's only caller) — the deterministic witness for "a load was spawned", paired with a 0 ms `refute_receive`.
A first load that never succeeded with no rows renders `#tasks-load-error` ("Could not load tasks.") INSIDE `#tasks-list`; a failed BACKGROUND reload keeps the rows and renders `#tasks-refresh-error` ("Could not refresh tasks.") ABOVE `#tasks-list` (strip via `render(view)`, rows via `render_tasks_list(view)`).
Recovery: delete the seam, `render_click(view, "retry_load")`, then wait `tasks_error == nil`.
`flush_tasks_load/2` must be the LAST statement of every test that mounts `~p"/tasks"`: a store read still in flight when the per-test `IsolatedTaskStore` stops the Store would print an `[error]` crash report in the between-test gap.

## API Surface

No module is tested at this node; adding a support unit means adding it under `lib/evo_dash_web/live/tasks_live/` AND a suite file here, then listing it in `../CONTEXT.md`.

## Constraints

- Do not reintroduce a physical-path cache suite here: the workspace point's physical path is read by `ProjectsLive.PhysicalPath` and covered in `../projects_live/physical_path_test.exs`.
- A workspace run carries `:workspace` + `:workspace_point`/`:vct_point` opts and the result `repos` map facts are read through `EvoDashWeb.WorkspaceFacts`; the Tasks page itself reads only the card's projected summary.
- Only genuinely global-forcing suites are `async: false` (`tasks_live_test.exs` is one — the `IsolatedTaskStore` singleton name) — never flip a unit suite here.

## Routing Table

No child directories.
