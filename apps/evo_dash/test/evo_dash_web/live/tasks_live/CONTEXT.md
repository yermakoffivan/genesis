# Test Directory — TasksLive support units
## Intent
This directory holds NO suite of its own any more: the Tasks page's support modules (`page_load.ex`, `task_detail.ex`, `session.ex`, `pause.ex`) are covered by the mounted page suite `../tasks_live_test.exs`.
`pause.ex` owns the workspace-run pause refusal (a workspace run is never pausable), pinned through the page's modal-open and confirm paths in `../tasks_live_test.exs`, not in a unit suite here.
The page's `action_busy` map, filters, archives, card detail and cancel/force-kill/close-session modals are all pinned in that same page suite.
App-wide async/wait rules: `apps/evo_dash/test/CONTEXT.md`; live-page cross-suite mechanics: `../CONTEXT.md`.
## API Surface
No module is tested at this node; adding a support unit means adding it under `lib/evo_dash_web/live/tasks_live/` AND a suite file here, then listing it in `../CONTEXT.md`.
## Constraints
- Do not reintroduce a physical-path cache suite here: the workspace point's physical path is read by `ProjectsLive.PhysicalPath` and covered in `../projects_live/physical_path_test.exs`.
- A workspace run carries `:workspace` + `:workspace_point`/`:vct_point` opts and the result `repos` map facts are read through `EvoDashWeb.WorkspaceFacts`; the Tasks page itself reads only the card's projected summary.
- Only genuinely global-forcing suites are `async: false` (`tasks_live_test.exs` is one) — never flip a unit suite here.
## Routing Table
No child directories.
