# Task Card Components — card contract & helper submodules

## Intent

The task card's data contract plus the helper families extracted from `task_card_components.ex`.
`EvoDashWeb.TaskCardComponents.task_card/1` renders from a 19-key task SUMMARY map and an optional lazily-fetched `detail`, and delegates the result/option/repo/workspace/archive/error rendering to the modules here, re-exported through `defdelegate`s on the parent module — call sites always use `EvoDashWeb.TaskCardComponents.<fun>`.
Every fact about a WORKSPACE run comes from the shared, total `EvoDashWeb.WorkspaceFacts` reader (parent node), never from an ad-hoc opts/map shape read.

## Routing Table

- `./result_render.ex` → `render_result/1,2`, `render_result_full/1`, `result_copy_text/1`, `branch_badge_class/0`, `ordinary_result/1` (the plain-result body, reused by the workspace wrapper).
- `./options.ex` → `objective_text/1`, `render_options/1,2`, `render_options_full/1`.
- `./repos.ex` → the repo-entry readers/renderers: `workspace_repos/1,2`, `task_repos/2`, `result_repos/1`, `result_repos_badges/1` — §Workspace runs.
- `./workspace.ex` → `EvoDashWeb.TaskCardComponents.Workspace`: the workspace presentation — `workspace_badges/1`, `workspace_summary/1`, `workspace_panel/1`, `context_facts/1`, `short_sha/1` — §Workspace runs.
- `./archive.ex` → the `detail.archive` envelope readers (`archive_state/1`, `archive_records/1`, `archive_total/1`, `archive_dropped/1`, `archive_exhausted?/1`, `archive_server_total/1`, `archive_agent_results/1`, `archive_loading_more?/1`, `archive_more_error/1`) + `archive_opt?/1` (a `defdelegate` to `EvoDashWeb.ArchiveHelpers.archive_opt?/1` — the ONE archive opt-in predicate, shared with the review page).
- `./errors.ex` → the structured failure-record readers `task_error/1` / `error_field/2`.
- Card chrome — `task_card` root + `data-variant` (`flat` list row default, `raised` opt-in) + `data-selected`, `task-card-accent`, `task-card-status`, `task-card-panel`, all surfaces/elevation CSS-owned in `assets/css/surfaces.css` → §Card chrome.

## Task Cards & the Summary-Map Contract

The sidebar "Active Tasks" section in `Layouts.app` is fed by `@running_tasks` / `@pending_tasks` — lightweight **summary maps** from the statuses-filtered `EvoGit.TaskRegistry.list_tasks_summary([:running, :pending, :finalizing, :cancelling, :awaiting_input, :pausing, :paused, :completed])` (the pause pair is included so a paused task stays findable and resumable). `layouts.ex` declares only those two attrs (there is NO `@tasks` attr; the dashboard renders no main task list).
The Tasks page renders `task_card/1` from the same summary maps and fetches the heavy payload per expanded card into a separate `detail` entry; Review is the only page that still loads full `%TaskInfo{}` structs directly.

### The summary-map contract

Plain maps with `EvoGit.Store.Operations.Summaries`' 19 keys: `id, status, review_status, started_at, finished_at, type, project_path, opts, branch_name, model_id, agent_count, base_sha, commit_sha, lease_expires_at, updated_at, error, session_mode, pause_kind, linked_workspace_point`. `session_mode` is the persisted string `"oneshot" | "interactive"` (NULL decodes to `"oneshot"`); older or hand-built summary maps may omit it, so every read is `Map.get(task, :session_mode, "oneshot")`. `pause_kind` is the `:clean | :dirty | nil` pause provenance (18th key; the 19th, `linked_workspace_point`, is a store-owned annotation no card reader consumes), also read defensively (`Map.get/2`) for legacy rows. `opts` is a decoded keyword list; `error` is the lenient atom-keyed failure record (nil unless `:failed`); `updated_at` is a raw ISO string. EXCLUDED: `result`, `logs`, `usage`, `archive_metadata` (and other TaskInfo fields such as `ref`).

### Interactive sessions (`:awaiting_input`) — reply box + close action

`:awaiting_input` is a NON-terminal status: the task's root agent is a live interactive session, idle and waiting for the user.
`task_card/1` declares `attr(:session_agent_id, :any, default: nil)`; when it is non-nil AND the task status is `:awaiting_input` the card renders `TaskCardComponents.Session.session_panel/1` directly under the objective block — a `name="message"` textarea in a `<form phx-submit="session_send_message" phx-value-task_id={@task.id}>` plus a **Close session** button (`phx-click="open_close_session_modal"`). Every other card renders byte-identically (no wrapper element, no hidden form).
`session_panel/1` lives in `./session.ex`, is imported (never also `defdelegate`d — a same name/arity clash), and implements no dialog itself: the owning LiveView owns the close confirmation modal.
The reply is NOT optimistically echoed — a sent message shows only once the server re-renders session state (the task status leaves `:awaiting_input` while the next turn runs).
Status styling: the badge/label use the violet family (`Helpers.task_status_badge/1`), the collapsed card's badge pulses like the running one but stays visually distinct, and the label reads `gettext("Awaiting input")` with a `gettext("(waiting for you)")` suffix — the raw atom is never rendered.
Action gates: graceful **Cancel** is visible for `[:pending, :running, :awaiting_input]`; **Pause** for `[:running, :pausing]` AND a pausable, non-interactive run — see below; **Resume** for `:paused`; **Force kill** (three-dot dropdown, Danger zone) for `[:running, :awaiting_input, :cancelling, :pausing, :paused]`; Delete is unconditional.

### Task pause / resume (`:pausing`, `:paused`) — controls, `action_busy` and the explainer

A paused task is a NON-terminal, resumable resting state and a pause is a SNAPSHOT of the whole task tree — every agent frozen at its current position (at a turn boundary, or parked inside its subagent batch, where a parent waiting on subagents stays waiting), with no subagent call completed or merged and no child result collected at pause time.
`:pausing` is the whole tree being frozen under a bounded quiesce (in-flight TOOL batches may finish, up to a bounded budget, then a forced freeze); `:paused` means every agent's frozen position is durable, and a resume THAWS that tree in place with the same agent ids.
`pause_kind: :clean` means every agent proved it reached its freeze point inside the quiesce budget; `:dirty` means ANY of a host restart / lease sweep, a quiesce timeout that had to cut off a tool batch, or a freeze that could not be proven clean.
`task_card/1` declares `attr(:action_busy, :map, default: %{})` — in-flight async markers keyed by the STRING task id (`:pause` | `:resume`), read through the private total `action_busy/2` (a nil or non-map attr degrades to "nothing in flight" instead of raising).
**Pause** (`phx-click="open_pause_modal"`, `phx-value-task_id`) renders for `[:running, :pausing]` AND only for a one-shot, PAUSABLE run — `pause_offered?/1` is false when `Map.get(task, :session_mode, "oneshot") == "interactive"` OR `EvoDashWeb.WorkspaceFacts.pausable?(task)` is false, because the core refuses those with `{:error, :not_pausable}` (an interactive-session root, and every workspace run: a workspace keeps one worktree per member and is forced non-persistent in this version) and the control would be an action that can never succeed; `session_mode` is read defensively (absent → `"oneshot"`), and `WorkspaceFacts.pausable?/1` is true for every non-workspace task, so a legacy card keeps the control. `persistent_state` is deliberately NOT consulted — the summary does not carry it, so a `persistent_state: false` task still shows Pause and its `{:error, :not_resumable}` is surfaced by the TasksLive flash line instead. Pause is disabled while `@task.status == :pausing` or any marker exists for the task, and renders the spinner label `gettext("Pausing…")` in either case, with a `title` stating that it freezes every agent of the task and an in-flight tool call finishes first. The control emits `open_pause_modal` — the owning LiveView owns the confirmation modal.
**Resume** (`phx-click="resume_task"`, `phx-value-task_id`) is rendered only for `:paused`, disabled by any marker, spinner label `gettext("Resuming…")`; it is DIRECT for a `:clean` pause and carries a `phx-confirm` for a `:dirty` one (`resume_confirm/1` reads `Map.get(@task, :pause_kind)`) so the warning is seen BEFORE the click lands. Resume carries NO `session_mode` gate: a pause can only exist for a non-interactive, pausable run in the first place (a workspace run is never pausable, so it can never reach `:paused`).
**Force kill** stays available for `:pausing`/`:paused` (a freezing or stuck pause must always be killable); **Review never is** — `show_review_button?/1` is an allowlist over FINISHED statuses (`:completed`/`:cancelled`/`:failed`), and a pause is not finished, so a paused task is resumed, not reviewed.
The card renders its own status-driven paused explainer (no LiveView round-trip, full width, only for `:paused`): `pause_kind: :dirty` → an amber warning strip (`gettext("Resumed from a dirty pause: the pause may have cut off an in-flight tool call (a restart, a quiesce timeout or a forced freeze), so that call's files and background jobs may be partially applied. Resuming tells the agents so.")`) plus the snapshot/thaw line `gettext("Resuming thaws every agent of the task with its saved context and continues where it stopped; a parent that was still waiting on its subagents stays waiting.")`; `:clean` or nil (a legacy row) → the neutral info strip `gettext("Paused by you — a snapshot of every agent. Resuming continues from it.")`.
Status labels: the badge `cond` renders `gettext("Pausing…")` / `gettext("Paused")` (never the raw atom); the pulse set is `[:running, :cancelling, :awaiting_input, :pausing]`, so `:pausing` pulses amber and `:paused` never pulses; colours come from `Helpers.task_status_badge/1` / `task_status_dot_class/1` / `task_status_tint/1` (amber for `:pausing`, the `info`/blue family for `:paused`).

### The `detail` attr — lazily-fetched heavy payload

`task_card/1` declares `attr(:detail, :map, default: nil)` next to `task`/`show_details`/`current_node_id`:
`nil` (nothing requested yet) or `%{state: :loading | :ok | :error, task: %EvoGit.TaskInfo{} | nil, error: term() | nil, seq: pos_integer(), archive: nil | %{state: :loading | :ok | :error, entries: [map()], total: non_neg_integer(), next_offset: non_neg_integer(), loading_more?: boolean(), more_error: term() | nil, error: term() | nil, seq: pos_integer(), agent_results: %{agent_id => %{state: :loading | :ok | :error, entry: map() | nil, error: term() | nil}}}`.
`archive.entries` holds only the pages read so far (every entry OMITS its `"result"`), `total` is the true archive size, and `agent_results` carries the lazily fetched full entries per agent id.
`task` is only meaningful when `state == :ok`; `error` only when `state == :error`.
The template binds `lite = detail.task` when `state == :ok` (else nil) and `archive = detail.archive` (else nil) once at the top, plus `card_result = Map.get(lite, :result)` — so no template path ever dot-accesses a nil `detail`.
`state: :loading`/nil with no `lite` renders the loading placeholder; `state: :error` renders the retry-able error strip; neither can crash the card.

### Field-access rules for task-card components

- **Dot access (`task.field`) is safe ONLY for contract keys** — on a plain map a missing key raises `KeyError`, on a struct it returns nil.
- **`Map.get(task, field)` is safe for any key** (nil when absent).
- **Heavy fields live on `detail.task` only**: `Map.get(lite, :result)`, `Map.get(lite, :usage)`, `Map.get(lite, :logs)`; the summary map is never read for them.
- **The structured failure record `error` stays on the summary** (`task_error(@task)` + `error_field/2`), so both the collapsed strip and the expanded block work before any detail arrives.
- **Sidebar grouping is deliberately TOTAL against non-map entries** — `group_tasks_by_project/2` filters `running_tasks ++ pending_tasks` to `is_map/1` entries BEFORE `Enum.group_by/3`, so a stray non-map element (the assigns shade `EvoDash.ActiveTasks` ETS snapshots) is omitted instead of crashing the page with `BadMapError`. Do NOT remove this filter.

### Task detail view — Objective / Agent Message cards (expanded card + zoom modals)

The expanded card detail view (`@show_details`, TasksLive only) shows two direct cards in a 2-column grid (no nested card level), each with a copy button and a "Full" button:

- **Objective card** (when an objective exists): header `gettext("Objective")` + copy (`id="task-<id>-objective-copy"`, `phx-hook="ClipboardCopy"`, `data-content={copy_payload(objective_text(@task.opts)).text}` + hint title) + "Full" (`view_full_options` → Full Objective modal). Body = `render_options(@task.opts)` — the CAPPED objective preview in a `max-h-48 overflow-y-auto` container (byte note when truncated) + the mode badge and the target badge. Reads the SUMMARY's `opts`, so it renders before any detail arrives.
- The target badge is a WORKSPACE-aware pair: a workspace run (`EvoDashWeb.WorkspaceFacts.workspace?/1`) shows a `gettext("VCT point")` badge with `WorkspaceFacts.point/1` — its own directory is never presented as a repository path — while an ordinary task keeps the raw `opts[:path]` badge unchanged, and a workspace run whose point is unknown falls back to that raw path.
- **Agent Message card** (only when `lite` is present and `Map.get(lite, :result)` is truthy — the grid cell is simply absent until then): header `gettext("Agent Message")` + copy (`id="task-<id>-result-copy"`) + "Full" (`view_full_result` → Full Result modal). Body = `render_result(card_result, workspace: @task)` — always a capped preview, preserving the commit_sha/branch_name/tag/pr_url badges, the workspace context line, the No Changes notice and the Error/Crashed sub-headers.
- `render_options/2` takes `truncate:` (default `true` = in-card capped preview; `false` = the modal body, full text) — that keyword is the ONLY difference between the two render paths, so a new call site must choose deliberately. `render_options_full/1` and `render_result_full/1` are the `truncate: false` wrappers.
- Public helpers: `objective_text/1` (`(opts[:prompt] || opts[:objective] || "") |> String.trim()`, COMPLETE — shared with the collapsed preview, bounded only at render time) and `result_copy_text/1` (binary result → the string; `{:error, reason}`/`{:exit, reason}` → `inspect(reason, limit: :infinity)`; fallback → pretty inspect — COMPLETE, capped only by the caller's `copy_payload/1`). Both are reused by the zoom modals in `tasks_live.ex` (Full Result `id="full-result-copy"`, Full Objective `id="full-options-copy"`), whose bodies keep `max-h-[70vh] overflow-y-auto`. TasksLive owns the `"copied"` → "Copied to clipboard" flash handler.
- **Failed/error-result rendering**: `render_result({:error, reason}, …)` and `{:exit, reason}` inspect the reason (`limit: :infinity`) and preview the inspected STRING in a red "Error"/"Crashed" `<pre>` box (expanded card and Full Result modal alike); `result_copy_text/1` inspects the same way (test-pinned: `result_copy_text({:error, "boom"}) == ~s("boom")` — string reasons come out QUOTE-WRAPPED, atoms as `":killed"`). Any other term falls to the catch-all clauses, which pretty-inspect the whole term and then cap it.
- **Tuples never survive the Store Codec round trip**: `EvoGit.Store.Codec.encode_result({:error, reason})` stores `inspect(reason)` when `Jason.encode` fails on non-JSON-safe reasons, so `{:error, {128, "fatal: …"}}` arrives as `{:error, "{128, \"fatal: …\"}"}` and the render/copy inspect adds another quote layer — a machine-ish escaped dump. Consequence for core error-term design: persist a human-readable STRING as the reason.
- The structured failure record `error` (`%{kind:, source:, message:, stacktrace:}`, atom keys after `Codec.decode_error/1`, nil unless the task is `:failed`) is SEPARATE from the legacy `{:error,_}`/`{:exit,_}` result — both may coexist and both render: a compact strip on the COLLAPSED card (`truncate_string(error.message, 160)`, full message in `title`), and a full-detail block on the EXPANDED card (kind/source labels, full message, the LAST ≤8 frames). All reads go through `task_error/1` + `error_field/2` (atom/string-key tolerant, total for nil/non-map/legacy).

### Detail loading / error states (expanded card)

After the Objective/Agent Message grid the expanded card renders EXACTLY ONE of:

- `detail.state == :error` → an inline error-tinted strip `id="task-<id>-detail-error"` with `gettext("Could not load task details.")` and a Retry button (`phx-click="retry_task_detail"` + `phx-value-task_id`). Retry-able by construction — never an endless spinner.
- `lite == nil` (detail nil or `:loading`) → a compact placeholder `id="task-<id>-detail-loading"`: spinner + `gettext("Loading task details…")`.
- `lite` present → the heavy sections (Token & Cost Usage from `lite.usage`, Agents Spawned from the summary's `agent_count` plus the "Model" line from `EvoDashWeb.ModelLabel.task_label/1`, Execution Logs from `lite.logs`, lazy archive — next section).

### The "Model" line (`EvoDashWeb.ModelLabel.task_label/1`)

The Agents Spawned panel's `gettext("Model")` line renders the shared label derivation, never the raw legacy field.
A canonical task selection is persisted in the task `opts` (`:model_spec`, whose inner selection map keeps STRING keys) while `model_id` stays nil by design, so `ModelLabel.task_label(@task)` (summary first, then the lazily-fetched `lite` row as an equal-shaped fallback) renders `"<provider_profile_id> - <model>[ - <reasoning_effort>]"`.
The legacy `model_id` (top-level summary field, `opts["model_id"]` fallback) still renders for pre-canonical tasks, and a nil label hides the whole line — no "N/A" clutter.
The helper is total and never raises (odd `opts`, non-map tasks and unreadable selections all degrade to nil); the label is user configuration, so it is never gettext-wrapped or atomized.

### Lazy, paged archive disclosure (`load_task_archive` / `load_more_task_archive` / `load_task_archive_agent_result`)

The expanded card's archive section renders only when `lite` is present AND (`Keyword.get(@task.opts, :archive) in [true, "true"]` via `Archive.archive_opt?/1` (imported into the card module) OR the archive envelope has been fetched) — the summary map cannot tell whether records exist, so `opts[:archive]` is the opt-in signal.
Header row: `gettext("Archived Agent Details")` + a `phx-click="load_task_archive"` `phx-value-task_id` button (`gettext("Show archive")`) shown only while `archive == nil`.
Body states (`archive_state/1` + `archive_records/1` + `archive_total/1` + `archive_loading_more?/1` + `archive_more_error/1` + `archive_agent_results/1`, all TOTAL): `nil` → muted `gettext("The archive loads on demand.")` hint; `:loading` → spinner + `gettext("Loading archive…")`; `:error` → error-tinted strip `gettext("Could not load the task archive.")` + the same `load_task_archive` retry button; `:ok` with `entries == []` → `gettext("No archived agents for this task.")`; `:ok` with entries → `<EvoDashWeb.ArchiveComponents.archive_details archive_metadata={entries} total={archive_total(archive)} dropped={archive_dropped(archive)} exhausted?={archive_exhausted?(archive)} server_total={archive_server_total(archive)} agent_results={archive_agent_results(archive)} loading_more?={archive_loading_more?(archive)} more_error={archive_more_error(archive)} task_id={@task.id} export_url={with_node_param("/tasks/#{@task.id}/export", @current_node_id)} />`, which owns the count/range label, the "Load more" button (`load_more_task_archive`), the per-agent "Show result" button (`load_task_archive_agent_result`) and the node-aware "Export JSON" link (bare on the local node, `/tasks/<task_id>/export?node=<target_id>` while viewing a remote node).
The envelope's optional fields are `dropped: non_neg_integer()` (leading rows evicted by the retention window), `exhausted?: boolean()` (a short/empty page arrived) and `server_total: non_neg_integer() | nil` (the archive's true size for the label); the readers `archive_dropped/1` (non-neg integer, else 0), `archive_exhausted?/1` (boolean, else false) and `archive_server_total/1` (non-neg integer, else nil) are TOTAL, so an envelope without them (or with a missing/absent per-page `total`) still renders.
The card never auto-fetches a page or a result: every fetch comes from one of those three clicks, and each agent's `result` is rendered capped once the LiveView folds it back into the envelope.

## Workspace runs (`vct:///workspaces/<slug>`)

A workspace groups one or more projects (`docs/workspace-model.md` §1): a task admitted on a workspace point runs ONE agent scope over the workspace's ordered MEMBER repositories, writing one worktree per member. It is a MULTI-REPO run, never pausable (§3) and never a read-only “virtual node with zero repos”.
Its persisted opts carry `:workspace` (a `%EvoGit.Core.Workspace{}` or the string-keyed map of `EvoGit.Core.Workspace.to_map/1` — `"point"`, `"slug"`, `"name"`, `"path"`, `"members"`, each member `%{"id", "role", "name", "path", "point"}`) plus `:workspace_point` / `:vct_point`.
Its result carries `repos: %{member_id => %{"commit_sha", "branch_name", "base_sha"}}` — an entry per member, where a nil branch means “this member changed nothing” and the entry is KEPT (§3) — the PRIMARY member mirrored into the top-level `commit_sha` / `branch_name`, and `vct: %{"point", "commit_sha"}` for the workspace-CONTEXT commit in the VCT root repository (never a task branch).
Every one of those facts is read through `EvoDashWeb.WorkspaceFacts` (`workspace?/1`, `name/1`, `point/1`, `pausable?/1`, `members/1`, `member_count/1`, `result_repos/1`, `repo_entries/1,2`, `context_commit/1`, `context_point/1`), which is TOTAL over a summary map, a `%TaskInfo{}`, a decoded opts keyword list, a result envelope or nil — a legacy task reads as “not a workspace” and renders exactly as before.

- **COLLAPSED card** — the badge row gains `Workspace.workspace_badges/1` (`name: {display name}` + `ngettext("%{count} repo", "%{count} repos", count)`; deliberately NO “Read-only”, NO “Virtual node”), and one `Workspace.workspace_summary/1` line shows `gettext("VCT point")` + the point (`break-all` mono, wrapping safely). The member roster replaces the old physical-path row: there is no `:virtual_node_path` attr any more.
- **Repo indicator** — `task_repos(@task, @detail)` feeds `result_repos_badges/1`: every workspace member is listed from the summary's roster (member order, primary first) as soon as the roster is known, and each entry carries `known?: false` until the lazily-fetched detail result reports that member — an unknown entry renders as its name chip alone, so an outcome is never invented and “no changes” is never claimed.
- **EXPANDED card** — `Workspace.workspace_panel/1` renders in the detail body for a workspace run: `gettext("Workspace")` header, the name badge + repo count, a `dl` with `gettext("VCT point")` and the LABELLED `gettext("Workspace context commit")` (8-char badge, full value in `title`; the commit comes from the detail result's `vct` map, so it is absent until the detail lands), then a `gettext("Member repositories")` list in MEMBER ORDER — a `Primary`/`Member` role badge, the member name, and its path (or a muted “path unavailable” for an unresolved member).
- **Agent Message** — `render_result(card_result, workspace: @task)`: the wrapper renders `ResultRender.ordinary_result/1` (the historical body) plus `Workspace.context_facts/1` when the result carries a `vct` map. The “Repositories” section inside the body keeps its member/per-repo badges through `workspace_repos/2`.
- Pause is never offered for a workspace run (`WorkspaceFacts.pausable?/1` is false); Resume / Force kill / Cancel keep their status-only contracts, and the `action_busy` map contract is unchanged.
- `task_card/1` reads `workspace?`, `workspace_name`, `workspace_point`, `workspace_members`, `workspace_member_count` and `workspace_context_commit` ONCE per render in the derived-values block (`card_result` is the lazily-fetched result, nil until the detail lands); every read tolerates a nil `detail`.

### Repo-entry readers (`repos.ex`)

The `repos` result value stays STRING-keyed after the Codec round trip (`%{repo_id => %{"commit_sha" => sha, "branch_name" => branch | nil, "base_sha" => sha | nil}}`), so every reader handles atom and string keys.

- **`workspace_repos(subject, result \\ nil)`** → `[%{id, name, role, commit_sha, branch_name, changed?, known?}]` in MEMBER ORDER (primary first, never alphabetical), roster from `subject` and per-repo facts from `result` (falling back to the subject's own result); `known?` is true only when the resolved result reports a `repos` entry for that member, and only then does `changed?` mean anything (a member without changes keeps `changed?: false` and a nil branch); `nil` for a task that is not a workspace run, so a legacy card renders byte-identically.
- **`task_repos(task, detail)`** → the COLLAPSED card's entries. Workspace run: `workspace_repos/2` ALWAYS — one entry per roster member (in member order) whether or not the detail result has landed, each member the result does not report yet carrying `known?: false` (`nil` only for an empty roster). Legacy task: the RESULT's `repos` map only — the primary entry (from the summary's `commit_sha`/`branch_name`, filled in from the result's `primary` entry when the summary lacks them) plus one entry per remaining repository id in the lazily-fetched detail result, ordered primary first; `nil` before any detail lands (the summary alone cannot tell a multi-repo task) and `nil` for a result reporting no repository besides `"primary"`. A stored legacy `opts[:foreign_repos]` value is NEVER read (`docs/workspace-model.md` §4).
- **`result_repos/1`** → the ROSTER-LESS normalization of a result VALUE (`{:ok, %{…}}` unwrapped): `[%{id:, commit_sha:, branch_name:}]`, `"primary"` first then the rest sorted by id, `nil` for legacy/error/crash results and maps without a usable `repos` map (non-map entries dropped). It serves `render_result_full/1` (a result handed over without its task) and every pre-workspace task — `ResultRender.repos_for/2` answers through it whenever the subject handed in under `:workspace` is NOT a workspace run, so a legacy task still renders the `Repositories` section from its result's `repos` map; use `workspace_repos/2` whenever the roster is available — member order and display names come only from it.
- **`result_repos_badges/1`** (attrs `repos` required, `size_class` default `"text-xs"`) renders one compact row per entry: `name: <short sha> (<branch>)`, short sha always with the full value in `title`, and a muted `gettext("no changes")` for EVERY KNOWN entry whose branch is nil (a workspace member without changes keeps its entry — §3 — while a legacy entry without a `changed?` key falls back to the historical primary-only rule). An entry with `known?: false` renders as JUST its name chip (no colon, no sha, no branch, no “no changes” claim) — unknown is not “no changes”; an entry without a `known?` key (every legacy entry) renders today’s full row, and a non-map entry degrades instead of raising.

## Task-card Review button candidacy

`show_review_button?/1` (private) decides whether the collapsed card's Review link renders. Candidacy is deliberately RESULT-AGNOSTIC: EVERY FINISHED task (`:completed`, `:cancelled` or `:failed`) shows it, because a workspace run may have changed only a secondary member — requiring a non-empty primary `branch_name` or a `no_changes: true` result would hide legitimate review candidates, and a failed run keeps its branch plus any salvaged changes, which the review page renders honestly (the same route the workbench history panel gives every finished task). The ONLY exclusion is `:reflect` (repo-less) tasks (their `type` is read defensively via `Map.get/2`); pending/running/finalizing/cancelling/pausing/paused tasks never render it.

## Field-usage audit — conclusions

| Component / render path | Fields | Access |
|---|---|---|
| `Layouts.app` sidebar Active Tasks | `id`, `status`, `started_at`, `finished_at`, `opts`, `project_path` | dot on contract keys only (summary-safe) |
| `TaskCardComponents.task_card/1` | `type`, `opts`, `id`, `status`, `started_at`, `finished_at`, `agent_count`, `model_id` (legacy label fallback only — the Model line comes from `ModelLabel.task_label/1`), `review_status`, `commit_sha`, `branch_name`; `error`; the workspace facts via `WorkspaceFacts` (`opts`/result only) | dot on contract keys; `error` only via `task_error/1` + `error_field/2`; workspace reads total |
| `task_card/1` Agent Message / usage / logs / archive sections | `detail.task`'s `result`, `usage` (+ nested `usage.*`), `logs`; `detail.archive` via the `Archive` accessors (`entries`, `total`, `agent_results`, `loading_more?`, `more_error`) | `Map.get(lite, …)` + `not in [nil, []]` guards — hidden until the detail load lands |
| `render_result_full/1` | the result VALUE (`Map.get(lite, :result)`) from TasksLive's detail entry | TasksLive modal only |

- The ONLY dashboard-rendered task-list markup here is the sidebar Active Tasks section, which uses contract keys only — summary-safe.
- The card never fetches anything itself: `detail` (and its paged `archive`) is loaded by the owning LiveView, which also owns the `retry_task_detail` / `load_task_archive` / `load_more_task_archive` / `load_task_archive_agent_result` events.

## Render Cost — card-scoped

Every component here is a pure function component re-executed on EVERY LiveView render (nothing memoizes); the card's work is bounded by the caps below.

- `task_card/1` makes no `System.cmd`/`Port.open`/`File.*`/`GenServer.*`/`:erpc`/`EvoGit.*` calls at render time; the card is fed already-decoded maps/structs.
- COLLAPSED card: contract fields only, and it receives no heavy field at all — its sole repo work is `task_repos(@task, @detail)` (a member/entry walk over the roster plus, once loaded, the detail result's `repos` map). Per-card unconditional calls: `task_card_tint/1`, `task_accent_color/1`, `String.slice(id, 0, 8)`, `task_status_badge/1`, `objective_text/1` (interpolated TWICE — body + `title=` — so a long objective is HTML-escaped twice), `task_description/1` only when the objective is empty, the `WorkspaceFacts` reads (total, no I/O), `task_error/1`, `relative_time/1`, and `show_review_button?/1` + `with_node_param/2` when reviewable.
- EXPANDED card: work is bounded by the caps (16 KiB text previews, 200 log rows, 1 MiB copy payloads, 300 archive records). Each preview is computed ONCE per render and reused — never recompute it per field or per branch (`agent_summary/1` feeds one preview to both the Markdown and Raw branches).
- `render_result_full/1` runs only in the TasksLive modal, never on the page render.
- A slow task-card page load is no longer explained by these components — the collapsed render is summary-only; the cost sits in the LiveView's paginated summary load and the per-card detail fetches (outside this node).

## Card chrome — the CSS-owned surface system

The card's chrome is the dashboard's three-layer surface system in `assets/css/surfaces.css`; the markup only supplies class names and attributes, and the wrapper carries NO background/border/shadow/hover utilities.
`task_card/1` declares `attr(:variant, :string, default: "flat", values: ["flat", "raised"])` and writes it as `data-variant` on the root, plus `data-selected={@focused}`.
`flat` (the default, and the only variant `/tasks` uses) is a LIST ROW: canvas fill, hairline border, `box-shadow: none`, no accent bar — a long task list must not read as a stack of elevated cards.
`raised` is the opt-in CARD treatment (raised surface + the elevation token + the accent bar) for content read/decided as one unit; no caller uses it yet, so adding it is a caller-side attrs change only.
The root class list is `task-card min-w-0 rounded-xl border relative z-10 group has-[[open]]:z-30` + the status `tint` from `task_card_tint/1` (the flat variant's subtle wash — the helper is unchanged).
`task-card-accent` is the accent top-bar wrapper and `task-card-status` marks the LIVE status badge (the review badge stays a plain `badge`).
`task-card-panel` is the recessed shell of every nested detail/options panel — Objective, Agent Message, Token & Cost Usage, Agents Spawned, Execution Logs (`<details>`), the workspace panel and Archived Agent Details — which therefore keep only their spacing/radius utilities (`p-4 rounded-lg`, plus `motion-disclosure` on the logs disclosure) instead of a tinted `bg-*`/`border-*`/`hover:*` simulation of depth.
Selection, hover and `:focus-visible` are three distinct CSS treatments keyed on `data-selected`/`:hover`/`:focus-visible`; the accent belongs to the SELECTED object only, so no markup branch chooses a border or shadow for `@focused` anymore.

## Rendering Caps — task-card rows

`EvoDashWeb.Helpers.blob_preview/2` / `list_preview/2` are the single source of previews (see the parent `components/CONTEXT.md` → "Blob & Collection Rendering Caps").

| Site | Cap |
|---|---|
| `task_card_components.ex` in-card text (`@in_card_blob_limit`) | `16_384` bytes — the expanded Objective body and the Agent Message result, including the `{:error, _}` / `{:exit, _}` inspected reasons and the catch-all `inspect/2` path; note rendered by the shared `preview_limit_note/1` (defined in `task_card_components.ex`, called by the moved renderers) |
| `task_card_components.ex` logs (`@in_card_log_limit`) | the LAST `200` entries (`log_preview/1` = one reverse pass + `list_preview/2`, so no extra `length/1`); the summary badge comes from `log_summary_label/1` so it can never contradict the rendered rows ("last %{shown} of %{count}" above the cap, plain "%{count}" below it) |
| `task_card_components.ex` copy payloads (`@copy_payload_limit`) | `1_048_576` bytes — `data-content` IS materialized in the rendered HTML; `copy_payload_title/1` adds the hint title only when truncated |
| `archive_components.ex` archive tree (task-card path) | `300` records (`@max_agent_records`) per render; paging (100 per page) is the real archive bound, each record's `result` is `8_192` / `objective` `4_096` bytes |

The workspace panel and its member list render from the ROSTER only (no per-member diff/preview), so a workspace card adds no unbounded claim.

## Narrow-width (mobile) — branch-name badges

The branch-name badge appears at three sites: the per-repo badge in `result_repos_badges/1` and the two top-level branch badges in `render_result/2`.
They truncate on narrow viewports via the shared `ResultRender.branch_badge_class/0` (`min-w-0 max-w-[10rem] sm:max-w-[14rem] md:max-w-none`) plus an inner `<span class="truncate min-w-0">`.
daisyUI's `.badge` is `inline-flex` with no wrapping, so the ellipsis must live on a blockified inner span, and flex parents need `min-w-0` to shrink.
Reuse the helper for any NEW branch-badge site and keep the class string a literal so the Tailwind v4 scanner picks it up; the full branch name always shows at `md`+.
The workspace `VCT point` line wraps instead of truncating (`break-all`), and the member path is a `break-all` mono `<code>` with the full value in `title`.

## Notes for Agents — density & type scale

Markup in this subtree follows the dashboard's ONE density/type scale (`docs/ui-density.md`, skill `ui-density`); no file here writes an arbitrary font size.
The uppercase section headings in `result_render.ex` and `workspace.ex` (`Error`/`Crashed`/`No Changes`/`Agent Message`/`Repositories`/`Member repositories`) are `text-2xs font-semibold … uppercase tracking-wide` — all-caps micro labels, never `text-xs font-bold`.
Reading bodies use `text-base` (the Objective in `options.ex`), dense message/preview bodies `text-sm`, and ids/paths/badges/helper lines `text-xs` (13 px is the metadata floor; stacktraces stay `text-xs` mono).
Bordered message/notice panels and inset wells are `rounded-xl` — `p-3` inside a card, `p-4` for a modal/zoomed body — while controls and chips are `rounded-lg`; the session panel (`session.ex`) is a card-like panel (`rounded-xl p-4`) whose actions are `btn-sm`.
Radius and spacing stay in markup utilities, but the SURFACE (fill, hairline border, elevation, hover/selected/focus) of the card and its nested panels is CSS-owned — see "Card chrome" above; never rebuild depth with `shadow-*`/`bg-base-100`/`hover:*` utilities on a card or panel.
`errors.ex` and `archive.ex` render no markup (pure total readers); the class strings they feed live in the parent `task_card_components.ex`, as do the pinned collapsed-strip and expanded-error class lists in `task_card_components_test.exs`.
