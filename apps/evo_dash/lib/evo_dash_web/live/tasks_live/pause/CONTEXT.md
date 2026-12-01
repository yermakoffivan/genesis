# Pause — Pause / Resume Actions

## Intent
`EvoDashWeb.TasksLive.Pause` (`tasks_live/pause.ex`) owns the Tasks page's pause and resume bodies: the confirmation-modal handlers and the two off-process core calls.
A pause FREEZES the task's whole agent tree (in-flight tool batches get a bounded quiesce budget) and a resume THAWS it in place with the same agent ids, so both are slow and must never block the LiveView.
Both run through `EvoDash.SafeCall.start/3`, landing as the NESTED `{{:pause_result, task_id}, result}` / `{{:resume_result, task_id}, result}` messages the page folds in `pause_resume_result/4`.

## API Surface
- `open_modal/2` — opens the pause confirmation for `task_id` (setting `:confirm_pause_task_id` and niling the cancel/force-kill/close-session ids, so exactly one modal is ever open), or flashes the not-pausable refusal instead.
- `close_modal/1` — clears `:confirm_pause_task_id`.
- `confirm/1` — a nil `:confirm_pause_task_id` is a no-op; a refused row closes the modal and flashes WITHOUT calling the core; otherwise it closes the modal, collapses the card, sets `action_busy[task_id] = :pause` and starts `NodeContext.pause_task(node, task_id)`.
- `resume/2` — starts `NodeContext.resume_task(node, task_id)`, collapses the card and sets `action_busy[task_id] = :resume`; a nil `current_node` is a silent no-op.
- The page keeps the thin `handle_event/3` entry points (`open_pause_modal`, `close_pause_modal`, `confirm_pause_task`, `resume_task`).

## Workspace-run refusal (BOTH entry points)
- `refuse_pause?/2` scans the page's `socket.assigns.tasks` rows and is true when the id names a row for which `EvoDashWeb.WorkspaceFacts.pausable?/1` is false — a workspace run, or a legacy task created on a workspace point by an older build.
- The id compare is tolerant (`to_string/1` on both sides, because the page's rows carry the stored id and an event carries its string form) and FALSE for an id that is not on the current page, so no unrelated pause is ever refused.
- Both `open_modal/2` and `confirm/1` check it, so no modal opens, no `NodeContext.pause_task/2` call is made and `:action_busy` is never set.
- The ONE refusal line is `gettext("This task can't be paused — workspace runs and interactive sessions are not pausable.")`; the core's own answer for such a task (`{:error, :not_pausable}`) maps to "This task cannot be paused (interactive sessions and workspace runs can't be paused).".

## Core semantics the page presents
- Resume admission reads the task's durable ROOT row only (`EvoGit.TaskRegistry.Pause.read_root_run/2`; a child-only roster is refused); the resumed parent restores its transcript, pause checkpoint, worktree and branch from `agent_state.sqlite`.
- A resumed turn with dangling subagent calls re-attaches its batch or rebuilds it from the children's durable rows (`EvoGit.Agent.Resume.RosterBatch.plan/4` → `rebuild_subagent_batch/3`), while an intact `:clean_pause` resume skips repair.
- One gettext line per documented refusal: `:not_found`, `:not_running`, `:not_pausable`, `:not_resumable`, `:scheduler_unavailable`, `:not_paused`, a `{kind, _}` transport failure (`kind in [:exit, :throw, :error]` → "The node could not be reached — the task's state is unchanged."), plus a generic "Failed to pause task: %{reason}" / "Failed to resume task: %{reason}" with `inspect/1`.
- A `:dirty` pause is `phx-confirm`-gated on the card before it posts `resume_task`; a `:clean` pause resumes directly.

## Constraints
- Never call the core synchronously here: every pause/resume runs through `EvoDash.SafeCall.start/3`.
- Never set `:action_busy` for a refused pause, and never open the confirmation modal for a row this version cannot freeze.
- This module owns no modal markup beyond the decision; the page owns the confirmation assigns and the busy map, and clears the busy entry on EVERY result arm (success, refusal, captured exit).
- Tasks pause/resume only — scheduler pause (`system_live`), process pause (`processes_live`) and `/review`'s `resume` event are unrelated features with the same vocabulary.
