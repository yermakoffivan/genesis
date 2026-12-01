# Session — Idle-Session Reply & Close-Session Panel

## Intent
`EvoDashWeb.TasksLive.Session` (`tasks_live/session.ex`) holds the Tasks page's close-session confirmation modal; the reply box and the Close-session trigger belong to `EvoDashWeb.TaskCardComponents.task_card/1` (`task_card_components/session.ex`).
A task can be an INTERACTIVE agent session parked at the non-terminal `:awaiting_input` status (violet family): its agent is idle and waits for the user's next message, and closing the session is the ONLY non-cancellation way out of that state — the agent finishes its current work, commits and ends, so the task becomes reviewable.

## API Surface
- `confirm_close_session_modal/1` — stateless markup; the LiveView's `:confirm_close_session_task_id` assign decides whether it renders.
- Attrs: `task_id` (required), `session_agent_id` (default nil, renders an "Agent: %{agent_id}" line only when known), `busy` (default false — the confirm button is disabled and shows a spinner while the async close is in flight; a duplicate submit is also guarded server-side).
- Buttons post the LiveView's events `close_close_session_modal` (also the backdrop) and `confirm_close_session`.

## Reply path (owned by the page)
- The page load reports `awaiting_sessions` — `%{task_id => agent_id}` from `NodeContext.list_awaiting_input/1`, empty on a degraded read — and `session_agent_id/2` resolves a card's id tolerantly (string, integer or integer-parsed key).
- The reply box renders only for an `:awaiting_input` task whose session agent id is known.
- `session_send_message` (`%{"task_id", "message"}`) trims the text and flashes instead of sending when the session is no longer waiting or the text is blank; otherwise it runs `NodeContext.send_session_message(node, agent_id, text, :queue)` through `SafeCall.start/3` tagged `{:session_message_sent, task_id}` (the NESTED and a flat clause are both matched).
- A successful send flashes "Message sent" and reloads; every error shape flashes "Failed to send message: %{reason}", so the reply box can never wedge.

## Close-session path (owned by the page)
- `open_close_session_modal` / `close_close_session_modal` manage `:confirm_close_session_task_id`, mutually exclusive with the cancel, force-kill and pause modals.
- `confirm_close_session` resolves the agent id again and, when it is gone, clears the modal and flashes "This session is no longer waiting for input." without calling the core.
- A real close runs `NodeContext.close_session(node, agent_id, :normal)` through `start_task_mutation/5` tagged `{:close_session_result, task_id}`, so the busy entry clears and the card settles on every outcome.

## Constraints
- Keep this module stateless: the LiveView owns the open/closed assign, the busy map and every core call.
- Close session is offered only for `:awaiting_input`; it is never a substitute for Cancel or Force kill on any other status.
- Never render the reply box or the Close-session control for a session whose agent id the page could not resolve.
