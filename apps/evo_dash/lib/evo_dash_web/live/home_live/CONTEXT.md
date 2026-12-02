# HomeLive — Genesis Assistant (`/assistant`)

## Intent

Genesis Assistant chat page (`EvoDashWeb.HomeLive`, `GET /assistant`, sidebar **Assistant**); `/help` 302-redirects here via `EvoDashWeb.RedirectController`, query preserved.
A conversation is ONE long-lived interactive agent session (one agent id, one worktree, one `prompt_cache_key`); the agent id IS its address: `/assistant?session=<agent_id>`.
A conversation with NO project or workspace selection is repo-less (`repo_less: true`, `agent_module: EvoGit.Agents.SelfReflective`): no worktree, no git op, no subagents.
A workspace selection with at least one resolvable member is ALSO `repo_less: true`, but the core builds the workspace-scoped READ-ONLY shape from the workspace POINT (`docs/workspace-model.md` §3 "Interactive sessions"): it starts at the workspace point, reads the member repositories through the workspace's materialized directory, holds NO worktree of its own and spawns tasks for changes.
A project selection stays a general repo-less conversation whose selection is advisory metadata only.
A zero-member workspace is selectable but never starts a conversation (send-path gate below).
`EvoGit.Agents.SelfReflective` declares no subagent module in either shape.
When the node cannot run interactive sessions the page falls back to one-shot `:reflect` task-per-message mode (`session_mode: :one_shot`) with a gettext notice.

## Routing Table

Each entry names the module's load-bearing API only — the module is the full inventory; scenario detail belongs to its owning doc (`live/CONTEXT.md`, `lib/evo_dash/CONTEXT.md`, `components/CONTEXT.md`, `assets/js/hooks/CONTEXT.md`, `assets/css/CONTEXT.md`, `apps/evo_dash/test/evo_dash_web/live/home_live/CONTEXT.md`).

- `home_live.ex` (one directory up) → `EvoDashWeb.HomeLive` — ROUTER only: `mount/3`, `handle_params/3` → `SessionResolution.run/2`, one-expression events/messages, `render/1`, `terminate/2` → `Watch.detach/1`.
- `chat_bootstrap.ex` → mount assigns (`base_assigns/0`, `init/1`), chat scope (`reset_chat/1`, `new_chat/1`, `restore_status/1`), loader guards `stale?/3` / `stale_control?/3`.
- `session_resolution.ex` → `run/2`, the `handle_params/3` pipeline (node → attach → selection → params → model selection → source check → approval recovery → task tracking).
- `attach_pipeline.ex` → attach/history/agent-lookup/task loaders (`apply_attach/2`, `apply_history/3`).
- `attachment_pipeline.ex` → composer attachment events and `{:directory_picker_result, …}`.
- `stream_fold.ex` → watch lifecycle (`attach_stream/1`, `apply_watch_result/1`, phase/outcome folding, terminal handoff, `finalize_bubble/1`).
- `task_events.ex` → `"tasks"`/`"agents"` folds, follow/action/picker results, `node_aware_reload_tasks/1`, stop/cancel controls.
- `approval_dialog_state.ex` → `ApprovalWorkflow` wired into the page (recovery, arrivals/resolutions, decisions, dialog state).
- `workbench_scope.ex` → workspace picker, model/reasoning selection + snapshot result, node/connection events, source check/download.
- `session_actions.ex` → the ONLY session-RPC module: `url/2`, `parse_session/1`, `session_opts/2`, `start/2`, `send_message/6`, `close/3`, `load_attach/2`, `list/1`, `session_unavailable?/1`.
- `session_list.ex` → the BODY of the sidebar **Conversations** section (`load/1`, `build_rows/3`, `spawn_load/2`, `applied/4`, `session_list/1`); the layout owns the header.
- `send_path.ex` → send pipeline + finalize (`send_draft/3`, `dispatch_send/5`, `apply_send_result/3`, `start_session_chat/4`, `queue_session_message/4`, `restore_send/2`, `finalize_terminal/2`).
- `composer.ex` → `composer/1` over the shared `ComposerComponents.composer/1` shell (`kind="assistant"`); `interrupt_button/1`, `compose_disabled?/1`, `send_blocked?/1`.
- `attachments.ex` / `uploads.ex` → staging, caps, `to_message/2`, `describe_error/2`; native upload validation/progress/`cancel_all/1`.
- `transcript.ex` → transcript model, normalization/caps, streaming bubbles, `put_reasoning/3`.
- `delta.ex` → PURE, TOTAL delta reducer (`new/3`, `seed/3`, `meta/0`, `apply_batch/5`).
- `live_call.ex` → call-id-keyed projection of `:activity` replacements and appended chunks.
- `watch.ex` → consumer-local subscription + one consumer-monitored serial worker: `attach/1`, `ready/5`, `push/4`, `closed/4`, `snapshot_result/3`, `stream_active?/1`, `closed?/1`, `failure/1`, `detach/1`.
- `chat_state.ex` → persisted per-chat shape (`build/1`, `persist/1,2`, `restore/1`, `signature/1`, `mark_write/2`) over `EvoDash.ChatHistory`.
- `workspace.ex` / `workspace_component.ex` → selection map, VCT-token draft scope, async loads + the picker panel.
- `messages.ex` / `display_messages.ex` → `message_text/1` (thinking excluded), `to_entries/1`, the ONE `transcript/1` builder; bubble projection.
- `agent_stream.ex` → root-agent lookup, `message_count/1` gating, final/failed text extraction, `task_id_from_start/1`.
- `model_select.ex` / `model_selection.ex` → snapshot loading (`load/1`, `task_opts/4`) + canonical selection state.
- `approval_workflow.ex` / `approval_dialog.ex` → ephemeral request state, session scoping, off-process recovery, response routing; then the presentational `approval_bar/1` / `approval_dialog/1`.
- `assistant_message.ex` / `user_message.ex` / `chat_messages.ex` → chat surface rendering (`empty_state/1`, `session_ended_state/1`, `quick_actions/1`, `message_list/1`).
- `execution_indicator.ex` → `execution_indicator/1` + pure `state/1` / `tool_state/1`.
- `task_tracking.ex` / `task_card.ex` / `task_picker.ex` → followed-task links, action reconciliation, rendering.
- `source_gate.ex` → `SourceGate` (`visible?/1`, `blocked?/1`, `spawn_availability_check/3`, `spawn_clone/3`).

## Module shape (page router + support modules)

`EvoDashWeb.HomeLive` is the ROUTER only (entry points, one-expression clauses, hand-offs); behaviour lives in the support modules.
`AttachPipeline`, `AttachmentPipeline` and `StreamFold` expose `handle_info(socket, msg)` (socket FIRST); every other module exposes named handlers returning `{:noreply, socket}`.
Delegation is one-directional; support modules call each other directly, and the only module state is `ChatState`'s per-process write markers.

## Session model

`session_id` (the session agent id) lives in the URL (`?session=<agent_id>`) and is authoritative in `handle_params/3`: every param change re-resolves it, and a MISSING `session` param means the local draft / new-chat state.
URLs are built ONLY through the pure `SessionActions.url/2` → `/assistant`, `/assistant?session=<id>`, `/assistant?node=<node>`, `/assistant?session=<id>&node=<node>` (session first, node appended with `&`, invalid id omitted); navigation is ALWAYS `push_patch`, never `push_navigate`, so the LiveView process and its transcript survive.
`SessionActions.parse_session/1` is `Integer.parse/1` + a positive guard — no atom conversion, no `String.to_integer/1` rescue.
`session_mode` is `:interactive`, `:one_shot` (the `:reflect` fallback) or `nil` (fresh draft); the agent id is a positive integer, so it doubles as the `EvoDash.ChatHistory` chat id with no synthetic mapping.
Phases (`:starting | :running | :awaiting_input | :cancelling | :finalizing | :done`) map to `chat_status`: `:starting`/`:running` → `:running`, `:awaiting_input` → `:idle` (composer enabled), `:cancelling` → `:cancelling`, session gone / `:finished` → `:ended`.
`chat_task_status` is the DISPLAYED badge status (`:pending`/`:running`/`:finalizing`/`:cancelling`/`:completed`/`:failed`/`:cancelled`/`:paused`/`:pausing`/`:awaiting_input`; unknown → `nil`), so a restored idle session keeps its badge.
`EvoDash.NodeContext.close_session/3` is the only non-cancel way out of `:awaiting_input`.

## Send path

`send_chat/2` → `send_draft/3`, guards in order: `send_in_flight == true` → no-op (server backstop for the disabled Send), pending remote target → "connect first" flash, `session_attach_pending?` / `workspace_loading` → "wait for the project selection" flash, vanished draft project → flash; then `do_send_chat/3`.
`do_send_chat/3` trims, refuses a non-sendable status, an upload in progress, and an empty draft with no attachment, converts attachments via `Attachments.to_message/2`, resolves canonical model options through `ModelSelect.task_opts/4`, then dispatches.

| Situation | Action |
|-----------|--------|
| no session yet (`session_id == nil`, `chat_status == :idle`) | `SessionActions.start/2` with `session_opts/2` (`repo_less: true`, `agent_module: EvoGit.Agents.SelfReflective`, `objective:` = the text with NO preamble, `model_spec` only for an explicit canonical selection, non-empty `attachments`, `assistant_workspace`, `assistant_conversation_id`) → `{:ok, agent_id}` adopts it (chat id = agent id, `session_mode: :interactive`) + `push_patch` to `?session=<agent_id>` |
| session exists (`:idle` / `:running` / `:awaiting_input`) | `SessionActions.send_message/6` with text + attachments + policy — NO new task, NO new chat; with `:assistant_workspace` it routes through `NodeContext.send_message_with_workspace/5`, so a running exchange accepts only the SAME workspace and otherwise answers `{:error, :workspace_changed}` (flashed as a workspace-selection change, draft restored) |
| `{:error, {:session, :finished \| :not_found}}` on send | mark `:ended`, keep the cached transcript, flash "This conversation has ended…" with New chat |
| `start_session` unavailable / refuses interactive mode | fall back to `NodeContext.start_task(node, :reflect, mode: "reflect", objective: preamble <> "New message: " <> text, model_spec: …)`, set `session_mode: :one_shot`, show the one-shot notice; the optimistic user bubble is NOT duplicated (`start_chat/4`'s `user_appended?`) |

Reflect-fallback triggers (`SessionActions.session_unavailable?/1`): no session API, `:llm_not_configured`, `:session_api_unavailable`, and the refusals `{:interactive_root_only, _}`, `{:invalid_session_opts, _}`, `{:unsupported_session_mode, _}` (each also inside `{:start_session_failed, reason}`); transport errors (`{:erpc, :noconnection}`, `:timeout`) are NOT triggers — they flash and never silently change mode.
Any other start reason (`{:unexpected_start_result, other}`, `:unexpected_session_start`) rolls the optimistic bubble, draft and attachments back through `send_pending.prev` with "Failed to start the conversation: …" — no session adopted, mode unchanged; `{:unexpected_send_result, other}` plays the same role on the message path (`normalize_send/1`).
The core mints its own random-hex task id and never returns it, so the page resolves the session's task id afterwards from the agent summary (`list_agents/1` row `task_id`).
`session_opts/2` emits `path: <workspace point>` ONLY for a workspace selection with at least one resolved member, plus `:assistant_workspace` = `Workspace.normalize/1`; the core resolves that `vct:` path once and — because `repo_less: true` stays set — builds the READ-ONLY workspace-scoped session (context node at the workspace's materialized directory, workspace facts, canonical `:vct_point`).
No selection and a project selection omit `:path`, so the general `/assistant` chat stays repo-less (repo root `[system]`, no worktree, no branch) and reads the selection through `:assistant_workspace` as advisory metadata only (the "Authoritative selected project: <path|none>" prompt block, implicit `path` for `genesis_start_task`/`genesis_list_tasks`).
A ZERO-member workspace never reaches a session start: `SendPath.send_draft/3` refuses its FIRST message (`Workspace.empty_workspace?/1`, session_id nil) with "This workspace has no resolvable member repository. Add a member before starting a conversation.", and the picker's `#workspace-current-empty` note states the same, so it can neither become a workspace-scoped session nor degrade into a repo-less chat.
A workspace point resolving to no usable physical directory is refused `{:error, {:invalid_session_opts, {:vct_link_unresolvable, point}}}`, which `session_unavailable?/1` already classifies as a fallback trigger (one-shot `:reflect` notice), never a silent mode change.

## Queue, interrupt and Stop

The composer stays usable while `chat_status == :running`; only `:cancelling`, `:ended`, a pending remote target, an in-flight send and an unready model block it.
`send_in_flight` / `send_seq` gate the controls: `send_blocked?/1` disables Send and the interrupt button, `send_draft/3` refuses the same state server-side, `apply_send_result/3` drops a result carrying an older `send_seq`.
Sending while running posts policy `:queue` and appends a transient QUEUED echo: `queued_echoes` holds `%{id, text, at}` (newest 20) rendered after the last transcript entry as gettext "Queued — sent at the next turn boundary"; an echo is NOT a fake assistant message and is reconciled away on a real `message_count` increase or on stop/close/session switch.
`Interrupt turn` (`#chat-interrupt-button`, only while `:running`, labelled "Send now (interrupt turn)") posts `:interrupt`; **`:queue` and `:interrupt` are applied IDENTICALLY — both land at the next turn boundary**, so no copy may promise a chunk-level halt.
Stop is separate: `NodeContext.cancel_task/2` (graceful) on the session's task id, falling back to `SessionActions.close/3` when none is known, leaving the page `:cancelling` until the terminal event.

## Reattach

`handle_params/3` with `?session=<id>` sets `session_id`, `current_session_id`, `chat_id = session_id`, `session_mode: :interactive`, clears per-chat refs (`chat_task_id`, `chat_task_status`, `agent_message_count`, echoes), and restores the cached transcript from `ChatHistory.get_state(session_id)` via `ChatState.restore/1` (total — garbage degrades to defaults).
`spawn_attach/2` takes watch ownership FIRST (`StreamFold.attach_stream/1`), then spawns ONE supervised task tagged `{{:session_attached, seq, node, session_id, stream_seq}, …}` gathering `list_agents/1` + `list_awaiting_input/1` + `get_agent_history/2` into `SessionActions.load_attach/2`'s bare `%{summary:, awaiting?:, history:}`.
It applies only while `session_attach_seq` is current and node + `session_id` match; the captured `stream_seq` decides whether the attach surface applies (`apply_attach/2`) or only identity is taken.
A non-empty independent history replaces the cache through `Messages.transcript/1` only while no watch owns the surface; an EMPTY history never wipes a non-empty cached transcript (`apply_history/3` keeps it and its thought process, read-only); a first-ever attach with no cache keeps the empty transcript.
Session gone (no summary, not awaiting) with an empty cache → `#chat-session-ended`, disabled composer, New chat; with a cached transcript → read-only transcript + New chat; a history reply landing with no writer left is finalized by `StreamFold.finalize_bubble/1`, never left `streaming: true`.
Reattach NEVER starts a task on read.

## Empty states (inside `#chat-messages`)

An EMPTY transcript renders exactly one of two states inside the scroller while a non-empty one always renders `message_list/1`: `ChatMessages.empty_state/1` is the greeting (`#assistant-welcome`, project-aware copy only for a resolved project) with `quick_actions/1` (`#assistant-quick-actions`) sending its visible text through `send_message`, and `ChatMessages.session_ended_state/1` (`#chat-session-ended`) replaces it for an ended session, because an ended session cannot send.
The render wrapper carries `.assistant-column.is-empty` under the same condition (layout in `assets/css/assistant.css`).

## Conversation list (shared sidebar Conversations section)

No left rail: `SessionList.session_list/1` renders only the BODY of the shared app-layout sidebar's **Conversations** section, which `EvoDashWeb.Layouts.app` renders below Active Tasks on EVERY page; the page passes `session_list`, `session_list_loading`, `session_list_error`, `current_session_id` (and `current_page`).
Rows are the UNION of live root self-reflective agents parked at `:awaiting_input`/`:running` (`SessionActions.list/1` = `list_agents/1` + `list_awaiting_input/1`, read defensively through the call-time `:home_session_list_runner` seam) and cached `EvoDash.ChatHistory.list_chats/0` conversations; a live session wins over a cached chat with the same id (the agent id IS the chat id).
Rows are `%{id, title, marker}`, markers `:awaiting_input | :running | :ended`, ordered awaiting (newest id first), running (newest id first), then ended in cached order; `row_title/2` takes the cached first user message, else the core row's `objective`, else `gettext("Session %{id}")`, capped at 80 characters.
`SessionList.sync_context/1,2` retains preassigned rows on first sync only if the previous and current view prove the same available `{target_id, BEAM_node}`, else seeds from that exact scope in the same transport's `EvoDash.WorkbenchSidebarCache`; a gated or unresolved scope has no rows or load.
`spawn_load/2` bumps `session_list_seq`, sets loading, and reports `{{:session_list_loaded, seq, node}, result}` through `EvoDash.SafeCall.start/4`; `applied/4` requires a current seq, node and available scope, and a successful load replaces both rows and cache (even `[]`) while an error records it WITHOUT overwriting either.
The default remote `SessionActions.list/1` runner uses the tagged RPC boundary, so a failed remote read cannot appear as an empty list.
Rendering: `id="chat-session-list"`, "Loading…", a "Could not load conversations." alert, "No conversations yet." when empty, rows `id={"chat-session-#{id}"}`; on `current_page == :assistant` a row PATCHES via `SessionActions.url/2`, elsewhere it NAVIGATES (a cross-LiveView patch is illegal); the current row is highlighted with `aria-current="page"`, markers "Waiting for you" (`:awaiting_input`, violet), "Running" (running dot), "Ended" (muted).

## Approvals

`chat_agent_id` is the session agent id and `chat_task_id` the summary's `task_id` (legitimately `nil`), both set on adoption AND reattach.
`ApprovalWorkflow.init/1` + re-recovery run on every session switch (mount, reattach, adoption, new chat, close) so a previous session's requests never render, scoped by `Map.take(assigns, [:chat_id, :current_node_id, :current_node, :chat_node, :chat_task_id, :chat_agent_id])`.
Requests are recovered from the core (`EvoGit.CommandApproval.pending/0` via the `:approval_pending_runner` seam), never persisted (ephemeral, outside `ChatState`), and answered through the `:approval_responder` seam (default `NodeContext.approval_response/3`); matching is by `agent_id` OR the scheduler-MINTED `task_id` without a `tasks` row (a repo-less session's id comes from `SchedMeta`), and recovery/auto-open/notification gates key on `chat_node` plus those ids only.
`ApprovalDialog` is purely presentational — decisions travel through `ApprovalWorkflow` as the request id plus a whitelisted `"approve"`/`"deny"`.
`approval_bar/1` renders `#approval-status-bar`: a FIXED-HEIGHT (`h-10 shrink-0`) strip above the composer whose height is reserved whether or not anything is pending (arrival/resolution never reflows the column), holding the pending count, a "Review" button (`open_approval_dialog`), `#approval-recovery-error` with "Retry approvals" (`retry_approvals`, disabled while recovering) and `#approval-response-error` (only without a recovery error), truncated to one line.
`approval_dialog/1` renders `<dialog id="approval-dialog" class="modal" phx-hook="DialogModal">` with ONE request, `prev_approval`/`next_approval` chevrons ("1 of N", disabled at the ends) and a Deny / Allow-once pair (`approval_response` with `phx-value-request_id`/`phx-value-decision`, both disabled while busy); the page mounts it only under `:if={@approval_dialog_open}`, so the `<dialog>` IS the node a patch discards and carries `phx-remove={JS.hide(transition: {"motion-exit-fade", "motion-exit-visible", "motion-exit-hidden"})}` for every SERVER-initiated removal (exit-recipe rationale: `live/CONTEXT.md`).
`approval_dialog_open`/`approval_dialog_index` are LOCAL VIEW state (never persisted, reset by `reset_chat/1`), kept sane by `pending_approvals/1`, `auto_open_approval_dialog/1`, `step_approval_dialog/2` (clamp then wrap) and `clamp_dialog_index/2`; an empty list closes the dialog and every `pending_approvals` mutation runs `sync_approval_dialog/1`.
Tiers: evaluator requests show the exact original Elixir plus the target runtime (`target_text/1` reads the core-stamped `:target_node`, anything else → "Unknown target"), legacy command approvals show command + args, sudo/dangerous ones carry danger styling plus the sudo warning ("unrestricted Elixir — no rollback"), and a request's OWN optional `:warning` renders for ANY tier in `#approval-request-warning` exactly once.
`ApprovalWorkflow.requested_with_notification/2` admits only a FIRST owned live arrival and yields a privacy-safe payload (gettext `title`/`body`, `request_id`, opaque `scope`, request-scoped `tag`); `notification_host/1` feeds the always-mounted `#assistant-notifications` wrapper's `data-approval-scope` / `data-approval-request-ids` and the gettext `data-notification-label-*`, while `review_approval_notification` requires `%{request_id: string, scope: string}`, fails closed on a stale or nil scope (`notification_scope?/2`) and never calls `respond/3`.
Review and dismissal confer no authorization: `respond/3` rechecks owned pending id, decision whitelist and busy state, resolved-id tombstones block snapshot/broadcast resurrection, `{:approval_resolved, …}` re-syncs the index, and `approval_responses` maps request ids to response sequence tokens only (`{:ok, :ok}` acknowledged, `{:ok, {:error, :not_found}}` already resolved).
The dialog is accessibly named/described, focuses its static heading (`data-dialog-title`/`data-dialog-initial-focus`, never a decision button), returns focus to `approval-review-button`, and Close uses `data-dialog-dismiss` without `phx-click`/autofocus so the hook reports dismissal once; `approval_error` renders an honest retry message.

## Execution presentation

`ExecutionIndicator.execution_indicator/1` takes `chat_status`, `chat_task_status`, `chat_stream`, `pending_approval_count`, sits beside the interrupt button in the fixed-height status row, and reads only `chat_stream.delta.activity.phase` and `chat_stream.error` — never answer/thinking text, tool args/results or approval acknowledgements.
Every core phase has its own busy/waiting projection, including `:compressing` ("Compressing context…") and `:preparing` ("Preparing next turn…"), which must never fall through to the generic "Working…"; lifecycle and watch errors outrank cached activity, absent activity means Working, a stream failure means Live updates unavailable (not execution failed), and unknown tool outcomes say Status unavailable (not Done).
`#assistant-execution-status` is a polite atomic phase-only live region while shared tool rows disable live announcements; `state/1` / `tool_state/1` return `%{state:, label:, busy?:, tone:}`, and busy means active processing, not waiting for a slot, approval or retry.

## Layout, scrolling & motion

The transcript column is layout-stable end to end: an assistant entry's action footer ALWAYS renders, and the interrupt affordance sits in a constant `h-7` row (hidden only for an empty transcript with no pending approvals) that also hosts `ExecutionIndicator.execution_indicator/1`, so nothing outside the scroller changes height mid-turn.
`#chat-messages` (`phx-hook="AgentHistoryAutoScroll"`, classes `assistant-messages scrollbar-thin`) is scrolled by that hook — instant, coalesced, NEVER animated, "pinned" = within 56 px of the bottom, re-evaluated on user input only (hook internals: `assets/js/hooks/CONTEXT.md`); `assets/css/assistant.css` owns layout/overflow and `assets/css/app.css` keeps `min-height: 0`, `overflow-anchor: none`, `overscroll-behavior: contain`, `scroll-behavior: auto`.
`#assistant-notifications` is ALWAYS mounted and animates its own height with the shared helper (`motion-collapse-grid` + `data-motion-open={to_string(@approval_strip_open)}`, ONE child div carrying the `h-10` bar plus the notification end-slot), so un-hiding grows `grid-template-rows` 0fr → 1fr instead of jumping the column by 40 px; `@approval_strip_open` is `not ((transcript == [] or chat_status == :ended) and pending_approvals == [])`.
Every Assistant disclosure (`#assistant-thought-<entry_id>`, `#assistant-tracked-panel`, `#assistant-task-menu`, `#chat-attach-menu`) animates BOTH directions through `phx-hook="DisclosureMotion"` (`data-disclosure-state="closing"` before dropping the browser-owned `open`, `phx-mounted={JS.ignore_attributes("open")}`) with the global reduced-motion backstop, and the two transient menus add `data-disclosure-dismiss="true"` so the hook owns dismissal CLIENT-side.

## DialogModal hook contract (page-level dependency)

`phx-hook="DialogModal"` is mounted ON the `<dialog>`; `mounted/0` opens it with `showModal()` when available (else an honestly nonmodal visible fallback) and focuses static review content, never Allow/Deny.
Escape, backdrop and `data-dialog-dismiss` report `dialog_closed` EXACTLY once per dismissal through the hook's latch, never denial or authorization; `destroyed/0` removes its listeners BEFORE closing so a server-driven unmount reports nothing and restores viable return focus (hook internals: `assets/js/hooks/CONTEXT.md`).

## Attachments & uploads

The attachment pipeline mirrors `ProjectsLive.AttachFile`: picker ids `"chat_file"` (text), `"chat_file_image"`, `"chat_file_audio"` via `EvoDash.DirectoryPicker.pick(self(), picker_id, :file)` with results as `{:directory_picker_result, picker_id, {:ok, path} | :cancelled | :unavailable}`.
A text file appends `"\n\n---\n## Attached file: <basename>\n\n" <> content` to the message text; image/audio files stage `%{"type" => "image" | "audio", "name" => basename, "media_type" => IANA, "data" => raw bytes}` and base64 is applied ONLY at submit (`Base.encode64/1`).
At most 4 attachments of at most 15 MiB raw each; errors flash through `Attachments.describe_error/2`; pending chips carry a remove action (`chat_attachment_remove`, `phx-value-index`) and are cleared exactly on a successful send.
Attaching requires the LOCAL node (`current_node == node()`); a remote/pending node or a picker error only sets `attach_unavailable` and offers the manual-path form, whose reads run on the LOCAL filesystem (`attachment_pipeline.ex` → `AttachedFile.read/1`).
The shared `composer_surface/1` carries `.assistant-input-card` and renders the editor itself as `form#chat-form.workbench-composer-editor.assistant-message-form` via `editor_tag`/`editor_class`/`editor_attrs`, keeping `phx-submit="send_message"`, `phx-change="chat_input"` and `phx-debounce="250"`.
The final toolbar (`#chat-composer-controls`) is the form's immediate sibling inside `.assistant-input-card` and keeps the attach menu, workspace selector when applicable, followed-task control, model capsule, and Send/Stop in that order; it is outside `#chat-form` so its upload and manual path forms never nest, the Send button targets `form="chat-form"`, and the textarea is NOT `phx-update="ignore"`.
`Uploads` owns native upload validation, progress and consumption: an empty/whitespace draft with no completed attachment cannot send, uploads in progress block every send event while leaving the draft editable, browser upload works independently of the deployment host, server-path attachment is a separate local-node-only entry, and New chat / session / node switches cancel pending uploads.

## Caps

Transcript 200 entries (newest kept) × 8 000 rendered graphemes per entry; reasoning 40 per transcript entry and 40 live `thought_process` entries (a history-read rebuild assigns the whole uncapped `Messages.to_entries/1` list); 20 queued echoes; 4 attachments × 15 MiB raw; a one-shot preamble of the last 8 exchanges, 600 chars each, 4 000 total.

## Optimistic send & rollback

`start_session_chat/4` bumps `send_seq`, applies the OPTIMISTIC UI synchronously (user bubble, cleared draft/attachments, `chat_status: :running`, `chat_node`, `send_in_flight: true`), stashes `send_pending: %{kind: :start, seq:, text:, task_opts:, node:, session_id:, prev:}`, persists, then spawns `SessionActions.start/2`.
`queue_session_message/4` is optimistic the same way (`kind: :message` with `queued?:`, `policy:` and a `prev` that also carries `queued_echoes`): it appends the user bubble, adds the empty reply placeholder only for a fresh turn, pushes ONE echo when the turn was already running, clears draft/attachments and spawns `SessionActions.send_message/6`.
`apply_send_result/3` settles both kinds: a seq no longer matching `send_seq` is STALE and returns the socket unchanged apart from clearing the in-flight flag/pending map when they still belong to that seq; a live result dispatches on the stashed kind — `:start` adopts through `adopt_session/3`, falls back to the one-shot `:reflect` path with the user bubble ALREADY appended, or restores `prev` and flashes "Failed to start the conversation: …"; `:message` is settled-only (`send_succeeded/2` re-asserts draft/attachments and `chat_status: :running` and refreshes `TaskTracking`, `send_failure/3` runs `restore_send/2` before reporting the refusal).
No path can strand `send_in_flight: true`: `reset_chat/1` clears the flag/pending map and advances `send_seq`/`stop_seq`, and a stale or dropped result always leaves the composer usable; `stop_reply/1` / `finish_chat/4` follow the same shape with `stop_seq` and drop a result whose `stale_control?/3` or identity no longer matches.

## Streaming (Watch + Delta, push-only)

A mounted `?session=<id>` page holds one `%Delta{}` per watched agent and folds each `{:agent_delta, agent_id, seq, batch}` through `Delta.apply_batch/5`; batches are `{:activity, projection}`, `{:text, chunk}`, `{:thinking, chunk}`, `{:tool_call, id, name}`, `{:tool_result, id, status}`, `{:turn, info}`, `{:yield, text}`, `{:finished, status}`, and the reducer reports an `outcome` (`:yield` → idle + `:awaiting_input` + cleared echoes, `{:finished, _}` → ended + terminal status).
`Delta` is PURE and TOTAL (`new/3`, `seed/3`, `meta/0`, `apply_batch/5`, `streamed_text?/1`): it never advances `delta.seq`, never rejects stale batches and ignores unknown events, so the CALLER sequence-gates — a batch with `seq <= snapshot.seq` is dropped via `EvoGit.Agent.Stream.stale?/2`.
It keeps ONE assistant bubble per turn, accumulating text across tool calls and closing only at a boundary (`{:turn, …}`, `{:yield, …}`, `{:finished, …}`) through `Transcript.close_streaming/1` (which DROPS a text-less bubble), while `{:tool_call, id, name}` appends the `:running` `:tool` row without finalizing the bubble.
`Watch.attach/1` runs each half where it must run: the consumer-local PubSub subscription INLINE in the LiveView, watcher registration + snapshot in an `EvoDash.TaskSupervisor` child with the LiveView pid as consumer (the session monitors that pid).
The once-per-attach snapshot is the ONLY resync: `Watch.ready/5` admits only the current node/session/generation result and `Watch.push/4` buffers batches arriving before the snapshot then replays them only when newer, so `{:chat_stream_ready, …}` atomically installs the hydrated transcript, thought process, metadata and sequence baseline, applies `snapshot.phase` and folds replayed outcomes (no polling, no independent overwrite); `Watch.snapshot_result/3` accepts only a `%EvoGit.Agent.Stream.Snapshot{}` inside the flat registration answer or its SafeCall wrapper and returns `%{snapshot:, delta:, meta:, transcript:, thought_process:}` combining checkpoint `Messages.transcript/1` with `snapshot.activity` through the same reducer.
`stream_active?/1` includes pending AND FAILED watches in the current scope, so an independent attach/history result cannot overwrite their surface or phase, and independent reads capture `stream_attach_seq` and reject results after it changes.
A watch failure answers `{:error, socket, reason}`, RETAINS the failed watch's history ownership and surfaces at `chat_stream.error` (`#chat-stream-error`, Retry → `attach_stream/1`) — never an independent history read; the consumer-monitored serial worker serializes every register/unregister, treats a healthy same-scope attach as a no-op, keys scope on node AND agent, advances the generation on detach and settles worker-start failures as `{:watch_start_failed, reason}`.
A `{:finished, status}` with no current or last-closed turn answer requests exactly ONE final atomic snapshot through that same serial worker, and the terminal `{:agent_stream_closed, agent_id, %Snapshot{phase: :done}, seq}` handoff is admitted by `Watch.closed/4` directly (no registration, no history read) when agent/session, BEAM node, target identity, watch generation and sequences all match at or above every applied/buffered/required watermark.
`StreamFold.apply_watch_result/1` installs it atomically through `snapshot_result/3` (closes streaming entries, clears buffers and errors, advances the generation, seals the watch with `closed_seq`); a sealed watch keeps history ownership but ignores later ready replies, deltas, duplicate handoffs and worker failures, and `Watch.closed?/1` lets parent handlers ignore reordered non-authoritative events.
A `:starting` session ACCEPTS the watch (the core answers its pre-state snapshot — `phase: :starting`, `status` nil, `seq` 0, empty messages — mapping to `chat_status: :running`); the bounded 10 s retry (`:home_agent_watch_start_timeout_ms`) is LEGACY-NODE tolerance only, for `{:error, {:bad_state, :starting}}`.
`EvoDash.NodeContext` is the boundary (`subscribe_agent_deltas/1`, `unsubscribe_agent_deltas/1`, `register_agent_watcher/3`, `unregister_agent_watcher/3`, `watch_agent_snapshot/2`), and a WATCHED session never refetches its whole history on an `:agent_updated` message-count change (`Watch.stream_active?/1`) — the delta path persists chat state instead.
TWO surfaces: bubble text is a transcript entry (`text` + `streaming`) rendered by `AssistantMessage.assistant_message/1`, while reasoning and tool calls are THOUGHT-PROCESS entries `%{turn, timestamp, type, data}` (`AssistantMessage.thought_entry/1`, `:tool` rows via `AssistantMessage.tool_entry/1`); `Transcript.normalize_entry/1` rebuilds entries from known keys only, so a NEW entry field needs adding there to survive `ChatState.restore/1`.
Reasoning lives in each entry's `:reasoning` (preserved by `Transcript.normalize/1` + `ChatState` restore, filled per reply by `Messages.transcript/1`, replaced by `LiveCall`'s call-id-keyed thinking projection, and attached by legacy deltas through `Transcript.put_reasoning/3`), and a transcript updated WITHOUT `Messages.transcript/1` must attach each reply's reasoning explicitly because the global `thought_process` is a reducer output, not the presentation authority.
The turn meta line under the last assistant bubble (`Delta.meta/0`) is `chat_stream_meta` (`stream_meta` to `message_list/1`); detach (`new_chat`, leaving the session, node switch, terminal status, a successful close, `terminate/2`) unsubscribes inline and fires the watcher unregister in a supervised child (the session's own monitor is the real reaper), and model selection stays usable during a run but applies to the NEXT session only.

## Transcription contract (history → display bubbles)

`Messages.transcript/1` returns `%{transcript: transcript, entries: entries}`: `entries` is the raw `Messages.to_entries/1` projection feeding the collapsible thought-process panel, `transcript` the ORDERED display bubbles from `DisplayMessages.bubbles/1`.
Bubbles are `{:user | :assistant, text}` in chronological order (user1 → assistant1 → user2 → assistant2), one per surviving history message — never all user turns followed by one joined assistant blob: `:system` and `:tool` role messages never bubble, and an `:assistant` message bubbles through `Messages.message_text/1` (thinking parts excluded, empty/thinking-only skipped).
A `:user` message bubbles ONLY when user-authored: `DisplayMessages.user_authored?/1` reads the core's `metadata[:user_authored]` marker and answers `:unknown` when absent, and with `:unknown` the shape heuristics decide — the turn-0 wrapper is unwrapped to its `<objective>…</objective>` body while a `<context>`-prefixed message, `metadata[:checkpoint] == true` and injected notices (runtime-context refresh, `[NOTICE] `/`[WARNING] `/`[URGENT] ` prefixes, the turn-budget warning, the graceful-cancel save-work message) are dropped (heuristics: `live/CONTEXT.md`).
`Messages.transcript/1` is the SINGLE builder for both the history read (`apply_history/3`) and the watch snapshot, so it governs every attach/reattach and the persisted `ChatState` transcript; `bubbles/1` is total (nil/garbage → `[]`).

## Signature-gated chat persistence

`ChatState.persist/1,2` is the ONLY writer of chat state into `EvoDash.ChatHistory` and COALESCES pure streamed-text growth, because a delta batch arrives roughly every 75 ms while `ChatHistory.put_state/2` deep-copies the whole transcript + thought process through a GenServer call; `build/1` stays the pure defensive assigns → map extractor and `restore/1` the total mount-direction normalizer, so the persisted shape is unchanged both ways.
`write_state?/3` gates every write on `signature/1`, covering the AUTHORITATIVE parts only (`chat_status`, `chat_task_status`, `chat_task_id`, `chat_agent_id`, `session_id`, `session_mode`, `chat_node`, `chat_draft`, `agent_message_count`, the model-selection fields, `workbench_draft_key`, `assistant_conversation_id`, the NUMBER of queued echoes, and the transcript length plus each entry's `{id, role, streaming, tool_status}`).
Streamed CONTENT is deliberately outside the signature (an entry's `text`/`html`, its `:reasoning`, the `thought_process` buffer are what grows per batch), so a growing bubble alone never counts as a change; a CHANGED signature writes IMMEDIATELY and `force: true` always writes, while an UNCHANGED signature still writes once `@throttle_ms` (1000 ms) has elapsed since this chat's previous write.
The markers are PROCESS-DICTIONARY entries `{ChatState, :last_signature, chat_id}` and `{ChatState, :last_write, chat_id}` written together by `mark_write/2` — never a GenServer, ETS table or `:persistent_term` — so they die with the owning LiveView (a remounted tab's missing marker writes immediately) and a chat switch uses another key; `persist/2` still returns the socket and stays TOTAL.

## Assigns discipline (masked reads)

Every `assigns[:key] || default` read under `home_live/**` stays a MASKED read: keys are seeded by `ChatBootstrap.base_assigns/0` + `init/1` and completed by the `NodeAware`/`Appearance` on-mount hooks, but a helper may still receive a hand-built partial map, so a `KeyError` would be a real regression.
`ChatState.build/1` keeps every default on purpose (it must persist a hand-built partial map), and every support module reads its own keys masked; three keys are SEEDED with `assign_new/3` in both `ChatBootstrap.init/1` and `render/1` — `remote_targets` (→ `[]`), `connection_statuses` (→ `%{}`), `accent_color` (→ `"blue"`).
Making a read explicit requires seeding the key with `assign_new/3` — the defensive reads stay the contract and NEW keys read the same masked way.

## Workspace, task controls & session assertions

`Workspace`/`WorkspaceComponent` select an optional existing project or VCT workspace without reading its files: the picker has TWO labelled groups ("Recent projects" — recently linked project (repository) rows, `workspace_select` — and "Workspaces" — workspace links with an `ngettext` member-REPOSITORY count and a missing marker), and a workspace row expands through a pure server assign (`workspace_expand`) into its resolved members plus every unresolvable ref while picking the row posts `workspace_pick`.
The toggle/panel/submit copy says "Select workspace" (the conversation scope's unit is the workspace) while the recent-PROJECT group and the current-`project` label keep repository wording; `Clear workspace`/`Clear project` follow the selected `:kind` (`clear_label/1`).
`#workspace-panel` stays MOUNTED and toggles through the server-owned `data-motion-want` intent so the shared `MotionPanel` hook owns its fade, which is why click-away and Escape push the idempotent `workspace_close` (`Workspace.close/1`) rather than `workspace_toggle` (the panel's `phx-window-keydown` still fires while closed).
A selection is the total, term-safe map `%{kind: :project | :workspace, point: point | nil, path: execution_path, name:, node:, node_id:, members: [member], missing: [ref]}` persisted into `ChatHistory`; `path` is an absolute OS path for a project and the workspace POINT for a workspace (the execution and admission value session start sends as `:path`, never substituted by a member path), and `normalize/1` accepts a legacy map with no `:kind`/`:point` as `kind: :project, point: nil` while MIGRATING a `%{kind: :workspace, path: <member OS path>, point: <workspace point>}` to `path = point`.
A workspace's `members` are its READ and EXECUTION scope in stored order with the primary first (`[%{id, role, name, path, point}]`, `role` "primary" for the first and "member" for the rest); `missing` keeps reporting the point's unresolved/nested refs instead of substituting a member, and a workspace with ZERO resolvable members is still selectable but cannot start a conversation (its first send is refused inline, `Workspace.empty_workspace?/1`).
The map handed to a session as `:assistant_workspace` carries atom keys with `:path` = the point, so the core's identity comparison matches on the point; a changed selection reaches a LIVE session only through `SessionActions.send_message/6` → `NodeContext.send_message_with_workspace/5`, whose check answers `{:error, :workspace_changed}` (`update_assistant_workspace/3` stays unissued).
Members resolve in stored order inside the same supervised `SafeCall.start/3` load as the list (never in the LiveView, never polled), and a selection is LOCKED (`locked?/1`) while `session_attach_pending?` or `chat_status in [:running, :cancelling]`.
The panel shows an active workspace selection's name, its POINT, its ordered member table (role + name + path) and the honest `#workspace-current-readonly` note — this conversation reads the workspace's member repositories and changes happen by starting tasks — replaced by `#workspace-current-empty` when the workspace has no resolvable member, with missing refs listed; `select_linked/2` accepts an absolute path or a VCT point (project point → that project, workspace point → the workspace scope) and keeps its "no longer open on the selected node" error.
Draft and conversation scope identity is the VCT token (`DraftScope.project/1`-or-`DraftScope.workspace/1`, raw absolute path as the legacy fallback), so `workbench_draft_key` is `{node_id, target_node, scope_token, draft_id}`: one repo re-spelled keeps ONE draft while two points over one OS path stay separate.
`?wb_project=<raw absolute OS path or VCT point>&wb_draft=<draft id>[&node=<target>]` opens a scoped draft without starting a session (the first send owns session start), and the connected page resolves the URL's project off-process against the selected node's current links rather than trusting the draft's cached workspace, never resolving a pending remote target locally; a raw project path keeps its spelling and can adopt the resolved project's point-keyed draft, while a workspace is addressed only by its own point.
`git_project/1` is the ONLY value a git/Source-Control surface may receive (a project's OS path, the PRIMARY member's OS path for a workspace, nil when no binary/absolute member path exists), so no `vct:` value ever reaches git; `Workspace.context_name/1` is a display-only projection of a settled selection's name scoped by target id and BEAM node, and a loading/pending/unscoped selection supplies no override.
`TaskTracking` owns followed task links and action reconciliation, `TaskCard.card/1` renders them, and `TaskPicker` loads searchable paginated summaries on menu open with manual ID entry secondary; node/conversation/sequence guards reject stale responses, pending remote targets never use local data, and linked active/pausing summaries refresh every 3 s and stop at resting/terminal states.
Assistant actions use real structured approvals from the shared `EvoGit.TaskControl.Tools` catalog while MCP keeps its own transport authorization; a failed model snapshot stays an error (never a silent Auto), and static startup checks the assets and performs a full navigation on a version mismatch before initializing the Assistant, preserving node/session params.
The page has no workspace CREATE or RENAME event — the picker only lists/selects, creation lives on ProjectsLive (`create_workspace`), and no rename surface exists.

## Async contract (message tags + stale guards)

The LiveView never blocks on a store/registry/cross-node call: every interactive-session mutation is dispatched with `EvoDash.SafeCall.start/3,4` and settled by a tagged `handle_info` clause, so delta processing and timers keep running; render-critical loads run under `EvoDash.TaskSupervisor`.
`SafeCall.start/4` sends tags NESTED (`{{tag, …}, result}`); tasks spawned with `Task.Supervisor.start_child` + manual `send/2` carry FLAT tags, so a flattened clause silently never matches.

| Spawned by | Self-message | Stale guard |
|-----------|--------------|-------------|
| `spawn_attach/2` (after `attach_stream/1`) | `{{:session_attached, seq, node, session_id, stream_seq}, result}` | `session_attach_seq` + node + `session_id`; inner `stream_seq` decides whether the attach surface applies |
| `SessionList.spawn_load/2` | `{{:session_list_loaded, seq, node}, result}` | `session_list_seq` + node + available context |
| `async_lookup_agent/2` / `async_fetch_history/2` (`Task.Supervisor.start_child`) | `{:chat_agent_lookup, node, seq, task_id, stream_seq, agent}` / `{:chat_history_loaded, node, seq, agent_id, stream_seq, result}` | `stale?/3` + the matching id + `stream_attach_seq` + not `stream_active?/1` |
| `async_fetch_task/2` | `{:chat_task_loaded, node, seq, task_id, task}` | `chat_task_fetch_seq` + node + task_id |
| `SendPath.start_session_chat/4` / `queue_session_message/4` | `{{:chat_send_result, seq}, result}` | `send_seq` + stashed `send_pending.seq` + node/session identity |
| `TaskEvents.stop_reply/1` / `cancel_chat_task/1` | `{{:chat_stop_result, seq, node, session_id}, result}` / `{{:chat_finish_result, seq, node, task_id, assigns, reload?}, result}` | `stale_control?/3` + `session_id` / `chat_task_id` |
| `Watch.attach/1` (registration + snapshot) | `{:chat_stream_ready, node, seq, agent_id, result}` | `stream_attach_seq` + node + `session_id` + current `chat_stream.agent_id` |
| `ModelSelect.load/1` / `Workspace` loads | `{{:model_select_loaded, seq, target_node}, result}` / `{{:assistant_workspace_loaded, seq, request_scope, chat_id, kind}, result}` | seq + target node / request scope + chat id |
| `SourceGate` / `TaskTracking` / `TaskPicker` / `ApprovalWorkflow` | their `{:source_*}` / `{:assistant_*}` / `{{:approval_*}, result}` tags | `source_check_seq` + node / the captured `{node, conversation}` scope + seq / the monotonic approval token + chat scope |

`{:chat_send_result, …}` finishes the optimistic send in `apply_send_result/3` (adoption, one-shot fallback, or rollback to `send_pending.prev`), `{:chat_stop_result, …}` / `{:chat_finish_result, …}` finish stop and cancel, and `{:chat_task_loaded, …}` finishes the one-shot terminal handoff in `chat_task_loaded/2` → `SendPath.finalize_terminal/2` (dropped outright for a sealed watch).
Fallback refetches of the whole history are gated by `chat_fetch_seq` (agent lookup/history) and `chat_task_fetch_seq` (task reads), and `{:agent_updated, …}`'s `changed_fields` is a KEYWORD LIST (never a map) guarded with `is_list` + `Keyword.has_key?`.
Session-list refresh rides the node-filtered `"tasks"` debounce (`handle_info(:node_aware_reload_tasks, …)` → `TaskEvents.node_aware_reload_tasks/1`) and re-runs after a session is adopted or closed — no polling, and a loading flag always settles, including `{:error, reason}` from `SafeCall.run/1` or a supervisor-start failure.

## Known Issues

- **The whole transcript still re-renders on every delta.** `ChatMessages.message_list/1` is a plain function component, so one growing bubble re-renders up to 200 history rows per ~75 ms batch; a finalized answer re-uses its cached `:html` but unaffected bubbles are still diffed; the remaining lever is a change-tracked `live_component` keyed by entry id.
- **`EvoDash.ChatHistory` serializes every read/write through one GenServer** (`apps/evo_dash/lib/evo_dash/chat_history.ex`, OUTSIDE this node): `put_state/2` deep-copies the whole transcript per call, `list_chats/0` full-scans so `SessionList`'s private `cached_chats/1` issues 1 + N `get_state/1` calls, and the `{:current}` pointer has no client/node key, so a second browser on a shared host adopts the first viewer's conversation.

## Constraints

- No `try/rescue` around config/core loading; `{:error, …}` tuples from `NodeContext` are the failure channel.
- Config/model-selection state is loaded ONLY by `ModelSelection.assign_model_select/1` from the `handle_params/3` pipeline (mount and every `push_patch`/`push_navigate`) and never on a timer; there is no refresh event, so a cached bundle stays until the next param change.
- `ModelSelect.load/1` keeps no cache of its own: the local branch reads the core RAM snapshot (`Config.resolve/0`) plus `EvoGit.CustomAgents.ModelSelector.enabled?/0`, SYNCHRONOUS in `handle_params` for `nil`/`node()` and a supervised `EvoDash.SafeCall.start/4` task otherwise (the connected-remote branch reads `NodeContext.get_resolved_config/1`); only a COLD `EvoGit.Config.Cache` miss re-reads config from disk, and `model_select_loading` is set `true` only on the remote spawn and cleared by BOTH result arms.
- Starting or sending a conversation reloads and refreshes NO shared state: `SessionActions.start/2` → `NodeContext.start_session/2` → `EvoGit.RemoteNode` is a pure forward (no `Config.*`, no `Config.Cache.reload`, no `Watcher.notify_change`, no scheduler-config push, no `"config"`/`"vct"` event, no VCT-link mutation), so a successful start proves only that the scheduler's in-RAM `model_profiles` is non-empty and the explicit `model_spec` resolves; session adoption only re-runs THIS page's `handle_params` (`SendPath.adopt_session/3` → `push_patch`).
- The page subscribes to `"tasks"`, `"agents"` and `"approvals"` only (`home_live.ex`, in `mount/3`) plus `"agent:<id>"` via `Watch` — never `"config"` or `"scheduler_config"`.
- No code in this subtree reads `config.toml`/`credentials.toml` or computes config paths; the only file reads are user attachments (`attachment_pipeline.ex`, `attachments.ex`).
- Every new user-facing string is `gettext`-wrapped; Chinese comments only for short/ambiguous labels; never run `mix gettext.extract`/`merge`/`translate` during feature work.
- `?session=` parses with `Integer.parse/1` + a positive guard; no `String.to_atom/1` on client input.
- Never block the LiveView on a cross-node call, and assistant messages stay push-only (no history polling).
- Genesis-source availability does NOT gate chatting or sending (`SourceGate.blocked?/1` has no production caller; the gate is local-nodes-only); the wired path is the availability check, `download_source` and the System page card.
- Preserve interaction markers: `#chat-form`, `#chat-messages`, `#chat-llm-selection`, `#chat-composer-controls`, `#chat-interrupt-button`, `#chat-session-list`, `#chat-session-ended`, `#approval-status-bar`, `#approval-dialog`, `#approval-recovery-error`, `#approval-response-error`, `#approval-request-warning`, `#assistant-notifications`, `#assistant-welcome`, `#assistant-quick-actions`, `#assistant-execution-status`, `#chat-stream-error`, `#workspace-current-empty`, `#workspace-current-readonly`; keep the textarea label, Send/Stop, the interrupt label and Enter/Shift+Enter semantics.

<!-- genesis:local -->

## Test seams (resolved AT SPAWN/CALL TIME)

- `:home_session_attach_runner` (2-arity `(node, session_id)`), `:home_session_list_runner` (1-arity `(node)`), `:home_session_start_runner` (2-arity `(node, opts)`)
- `:home_session_send_runner` (4-arity `(node, agent_id, message, policy)`); `:home_session_workspace_send_runner` (5-arity `(node, agent_id, message, policy, workspace)`, used whenever `:assistant_workspace` is present)
- `:home_session_close_runner` (3-arity `(node, agent_id, reason)`); `:home_session_stop_runner` (2-arity `(node, agent_id)`, default `&EvoDash.NodeContext.stop_current_turn/2`, read by `TaskEvents.stop_reply/1`)
- `:home_agent_watch_runner` / `:home_agent_unwatch_runner` (3-arity `(node, agent_id, watcher_pid)`, defaults `register_agent_watcher/3` / `unregister_agent_watcher/3`, read inside the spawned task); `:home_agent_history_runner` (2-arity `(node, agent_id)`, default `&EvoDash.NodeContext.get_agent_history/2`)
- `:home_agent_watch_start_timeout_ms` (legacy `:starting`-refusal retry budget, default 10 s)
- `:approval_pending_runner` (pending-approval recovery read), `:approval_responder` (response route)
- `:source_availability_runner` / `:source_clone_runner` (Genesis Source check/download)

Each is `Application.get_env(:evo_dash, key, default)` read inside the spawned/loading function, so injecting an exiting runner proves the page survives with its loading flag cleared.

## Test pins

`ChatMessages.message_list/1` wraps every transcript row in `#chat-entry-<entry.id>`, and `Transcript.entry/3` generates unique-integer string ids, so history rebuilds do not preserve row ids across remounts.
Assert answer text OUTSIDE the Thought process details (history-derived thought entries can repeat it): a streamed answer has `.help-caret`, a finalized one exposes `button[id^="assistant-copy-"][data-content]` and ordinarily `.md-content`; the assistant message's `status_label/1` renders `:awaiting_input` as "Awaiting input" with the violet idle-session badge/dot colours from `EvoDashWeb.Helpers.task_status_badge/1` / `task_status_dot_class/1`.
`home_live_test.exs`'s `:reflect` assertions exercise the fallback path only, because its fixture configures `model_profiles: []` (so `start_session` answers `:llm_not_configured`).
`Delta` retains the streamed bubble's entry id across a turn boundary, so an authoritative yield updates that reply instead of appending a duplicate, and it ignores unknown events.
Per-suite coverage (mounted delta/`seq` cases, real-producer suites, approval and workspace fixtures): `apps/evo_dash/test/evo_dash_web/live/home_live/CONTEXT.md`.
