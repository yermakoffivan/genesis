# JS Hooks

## Intent

Phoenix LiveView JavaScript hooks for the EvoDash dashboard: plain JS objects with `mounted`/`updated`/`destroyed` lifecycles, attached by page markup through `phx-hook="<Name>"`.
`../app.js` imports and registers 26 hook names from 23 modules — 21 under `./`, plus `../browser_notifications.js` and `../dialog_modal.js` — and declares 7 more inline (`TauriDetect`, `PlatformDetect`, `PathAutocomplete`, `ClipboardCopy`, `AutoClearFlash`, `FocusInput`, `PaletteList`): 33 hook names total.
Eleven pure/helper modules are imported by those hooks and never registered: `motion_panel.js`, `workbench_menu.js` (`placeMenu`/`nextIndex`/`itemIndexFor`/`menuTarget`), `workbench_panel.js`, `workbench_panel_dom.js` (`createPanelHost`), `workbench_tabs.js`, `workbench_navigation.js`, `workbench_rail.js`, `workbench_history.js`, `workbench_page.js`, `workbench_windows.js`, `workbench_project_preview.js`.
There are ZERO `.exh` files, so every hook is hand-written in this directory and `colocatedHooks` resolves to an empty object.
`../app.js` is a thin entry: the `LiveSocket` + `hooks:` map, `longestCommonPrefix`, the inline hook objects, the `guide_client_id` connect param and the topbar/live-reload tail.

## API Surface

### Registration — hook, module, mount point

| Hook | Defined in | Mounts on |
|------|-----------|-----------|
| `SidebarCollapse` | `./sidebar_collapse.js` | `chrome_frame.html.heex` `<aside id="sidebar">` + `#sidebar-mobile-toggle`/`#sidebar-overlay`/`#sidebar-collapse-toggle` (Constraints) |
| `AdaptiveInput` | `./adaptive_input.js` | `task_form_components.ex` `.input-prompt` `<textarea phx-update="ignore">` (Constraints) |
| `LegendTooltip` | `./legend_tooltip.js` | `agents_live/tree_panel.ex` legend chips with `data-tip` + a unique id |
| `DiffViewer` | `./diff_viewer.js` | `review_components/diff_viewer.ex` `#diff-viewer` |
| `CommitGraph` | `./commit_graph.js` | `agents_components/commit_graph_view.ex` `#commit-graph` |
| `ListEnter` | `./list_enter.js` (default + `planListEnter`/`LIST_ENTER_CLASS`) | list wrapper with `data-list-enter-scope`; one `data-list-enter-key` per row |
| `InspectorMessages` | `./inspector_messages.js` | `agents_live/detail_panel.ex` INNER `#agent-history-<id>` with `data-inspector-scope`; `data-inspector-message` per entry |
| `Workbench` | `./workbench.js` (also `WorkbenchSection`, `WorkbenchWindow`) | `chrome_frame.html.heex` `#workbench-chrome` inside independent `#workbench-shell` — tab rail, sidebar widths, docks, and windows (sections below) |
| `WorkbenchGitHub` | `./workbench_github.js` (also `githubPushTarget`/`shouldPush`) | Source-Control footer `button.workbench-row.workbench-git-github-issues` in `project_git.ex`, carrying `data-github-push-target="#workbench-github-owner"` (section below) |
| `CapsulePanel` | `./capsule_panel.js` | every fused capsule `<details class="capsule dropdown dropdown-top">`: `#mode-speed-capsule`, `#task-llm-selection`, `#chat-llm-selection` |
| `DisclosureMotion` | `./disclosure_motion.js` (also the pure motion helpers) | `<details class="motion-disclosure">` |
| `MotionPanel` | `./motion_panel_dom.js` (pure in `./motion_panel.js`) | kept-mounted `.motion-panel` with `data-motion-want`; adopted by `#workspace-panel` |
| `UpdateStatus` | `./update_status.js` | `layouts.ex` `#update-status-hook` |
| `Guide` | `./guide.js` (also `guideClientId`) | `layouts.ex` `#guide-hook` |
| `PathAutocomplete` | inline in `../app.js` | `project_components` path inputs — Tab completes to the longest common prefix, a single datalist match autofills |
| `DirectoryPicker` | `./directory_picker.js` | `project_components/palette.ex` Browse buttons (`project-path-browse-button`, `new-project-location-browse-button`): click pushes `directory_pick` `{picker_id}`; listens for `picker_result:<picker_id>` |
| `FilePicker` | `./file_picker.js` | objective-editor `#objective-file-attach` `<details class="dropdown dropdown-top">`, a DIRECT child of `.input-controls` |
| `StatePersistence` | `./state_persistence.js` | `projects_live.html.heex` `#dashboard-root` (unless `@workbench_idle?`) — scoped `sessionStorage` save/restore + a 300 ms debounced watcher; key shape → `../CONTEXT.md` § Projects State Persistence |
| `BrowserNotifications` | `../browser_notifications.js` | projects notifications host (`#assistant-notifications` on Assistant) — advisory `task_notification` + `review_approval_notification` |
| `ClipboardCopy` | inline in `../app.js` | any copy button with `data-content` |
| `AutoClearFlash` | inline in `../app.js` | `core_components.ex` flash — auto-dismisses after 4 s except `client-error`/`server-error` |
| `AgentHistoryAutoScroll` | `./agent_history_scroll.js` (also the pure predicate) | `#chat-messages` and the OUTER `#agent-history-scroll-<id>` (`.agent-history-scroll`) in `agents_live/detail_panel.ex` |
| `AssistantComposer` | `./assistant_composer.js` | `home_live/composer.ex` `#chat-form` textarea: Enter submits, Shift+Enter newline, `isComposing`/`keyCode 229`/`event.repeat` ignored; contract → `live/home_live/CONTEXT.md` |
| `TauriDetect` | inline in `../app.js` | `projects_live.html.heex` `#tauri-detect` — pushes `tauri_detected` `{tauri}` |
| `PlatformDetect` | inline in `../app.js` | `projects_live.html.heex` `#platform-detect` — pushes `platform_info` `{platform}` |
| `DesktopQuit` | `./desktop_quit.js` (named) | `layouts.ex` `#desktop-quit-hook` wrapper — Tauri `quit-requested` pushes `desktop_quit_requested`; `desktop_quit_closed` releases the dialog |
| `DesktopQuitConfirm` | `./desktop_quit.js` (named) | desktop quit dialog's red Quit button — invokes Tauri `begin_quit`, then pushes `desktop_quit_confirmed` |
| `DesktopTitlebar` | `./desktop_titlebar.js` (also the pure decisions) | `layouts.ex` `#desktop-titlebar` (desktop mode only) |
| `DialogModal` | `../dialog_modal.js` | a `<dialog class="modal">` (`#approval-dialog` and review modals; section below) |
| `FocusInput` | inline in `../app.js` | command-palette search input — focus on mount and every update |
| `PaletteList` | inline in `../app.js` | command-palette list — scrolls `[data-selected="true"]` into view on re-render |

### ClipboardCopy — copy strategy & fallback

`ClipboardCopy` is the ONE copy mechanism for every copy button (Tasks, Code Review, Projects, Settings, Welcome): `phx-hook="ClipboardCopy"` + `data-content`; an empty `data-content` is a no-op.
Strategy in order: `navigator.clipboard.writeText(content)` in secure contexts (a rejection is `console.warn`ed and falls through) → a temporary off-screen `<textarea>` + `select()`/`setSelectionRange` + `document.execCommand("copy")`, removing it and restoring the prior selection (the plain-HTTP LAN path).
Every success runs `markCopied()`: push `"copied"` and tint the first `<svg>` `text-success` for 2 s; `"copied"` has flash handlers in `tasks_live.ex`, `review_live.ex`, `projects_live.ex` and `welcome_complete_live.ex` (SettingsLive has none).
If BOTH paths fail, no `"copied"` is pushed and a `console.warn` surfaces the failure.

### UpdateStatus — module-level once-bound listener/timer pattern

`UpdateStatus` is a global push-based hook with module-level flags (`updateListenersBound`, `updateTimersStarted`, `updateCurrentHook`).
`mounted()` returns early outside the shell (`window.__TAURI__ || window.__TAURI_OS_INTERNALS__`), sets `updateCurrentHook`, binds three window listeners ONCE (`phx:update_check_requested`, `phx:update_download_requested`, `phx:update_apply_requested` → the matching `invoke*`) and starts the timers ONCE (a 30 s startup check plus a 6 h interval); `destroyed()` clears `updateCurrentHook` only while it still points at this instance.
The `invoke*` functions call `window.__TAURI__.core.invoke` for `check_update`/`download_update`/`begin_update` and push `update_check_result`, `update_download_result`, `update_apply_confirmed`, `update_apply_failed` back through `pushUpdateEvent` (ref-guarded, try/caught).
Server side, `EvoDashWeb.LiveHooks.UpdateStatus` attaches its interceptors on EVERY page → `live_hooks/CONTEXT.md`.

### DesktopTitlebar — window controls, hook-owned drag, frameless request

`DesktopTitlebar` mounts on `#desktop-titlebar`, which the server renders only in desktop mode together with `data-desktop="true"` on `#app-layout` (that attribute drives `--shell-titlebar-h`); the strip is NEVER hidden and `data-desktop` is never removed by the client.
DOM contract: the strip root (`data-os="macos|windows|linux|unknown"`, `role="group"`, NO `data-tauri-drag-region` — the hook owns dragging) plus `#desktop-titlebar-minimize`, `#desktop-titlebar-maximize` (carrying `data-maximized` and the `.desktop-titlebar-glyph-maximize` / `.desktop-titlebar-glyph-restore` SVGs, the restore one starting `hidden`) and `#desktop-titlebar-close`.
The server renders those controls on every OS except macOS, an `unknown` OS included; macOS keeps its native traffic lights and renders none, and the OS always comes from the server-rendered `data-os`.
The controls click through to `minimize()`, `toggleMaximize()` and `close()` — never quit: the Rust shell intercepts `CloseRequested` and hides to the tray.
Dragging is hook-owned: ONE `pointerdown` on the strip root (`event.button === 0` and `isDragTarget(event.target)`) calls `startDragging()`, and ONE `dblclick` on the root calls `toggleMaximize()`; neither calls `preventDefault()` (that would break text selection), and no `phx-click` exists on the strip.
The pure `isDragTarget(el)` walks `el` and its `parentElement` chain and rejects an interactive `tagName` (`A`, `BUTTON`, `INPUT`, `SELECT`, `TEXTAREA`, `LABEL`, `SUMMARY`), `isContentEditable === true`, any `contenteditable` other than `"false"`, a non-negative numeric `tabindex` (`""` = `0`), the roles `button, link, menuitem, tab, checkbox, radio, switch, option`, and non-element input.
Frameless chrome is the dashboard's request: only AFTER the window handle is acquired and the controls/drag listeners are bound does the hook `invoke("set_custom_titlebar", {active: true})`, and it sends `{active: false}` once from one shared `pagehide`/`beforeunload` handler and from `teardown()`; a missing `invoke` only `console.error`s and the native title bar stays.
A missing/throw window handle keeps the strip VISIBLE but inert — nothing is bound, no chrome change is requested, and hiding it would leave an unclosable chrome-less window.
Maximized state is reflected on `#desktop-titlebar-maximize` by `isMaximized()` on mount and after each `onResized` (~50 ms trailing debounce): toggle the glyphs, write `data-maximized`, rewrite `aria-label`/`title` to "Maximize"/"Restore"; `updated()` re-applies the last state instead of re-binding.
The pure `chromeState({isTauri, os, isMaximized})` → `{visible, interactive, controls, maxLabel}`: `visible` is always `true`, `interactive` is strictly `isTauri === true`, `controls` is `["minimize", "maximize"|"restore", "close"]` for every OS that is not exactly `"macos"` (missing/empty/`unknown` included) and `[]` for macOS, and every call builds a fresh array.
Re-mounts are idempotent through `data-titlebar-bound` (cleared in `teardown()`); listeners, timers and the resize unlisten live on `this` and are released in `teardown()` (safe twice), and every IPC rejection/throw is `console.error`ed under `[desktop-titlebar]`.

### CapsulePanel — animated open/close + view drill-down

`CapsulePanel` owns the client half of every fused-capsule `<details>` root; the server only renders the markup (initial `data-capsule-view="model"`) and the persistence events.
Root attributes: `data-capsule-state="closing"` (present only while the exit runs; `css/app.css` keys the close keyframes off it and it is removed the instant the panel closes) and `data-capsule-view="model"|"provider"` (which `.capsule-view` shows; only roots with `.capsule-view` children ever receive it, so the mode+speed capsule never grows one); a closing Layer-2 submenu carries `data-capsule-sub-state="closing"` (its `open` is released by the shared close).
Every instance is independent: its own document `pointerdown` (capture) + `keydown` (capture) listeners, scoped to its own root.
Outside `pointerdown` (the press) and `Escape` run `closeAnimated()`; Escape also `preventDefault()`s and focuses the root `<summary>`, and only an actually `open` panel reacts.
`closeAnimated()` delegates to `closeAnimated(el, {panel: el.querySelector(".capsule-panel"), attr: "data-capsule-state", onComplete})` from `./disclosure_motion.js`; bookkeeping drops `openRequested` first, ignores a second dismiss while `closing`, and re-asserts the flag in the completion callback.
`destroyed()` removes every listener AND settles an in-flight close (root `data-capsule-state` plus every nested `details.capsule-sub` `data-capsule-sub-state`) with `fallbackMs: 0`.
ONE delegated `click` handler intercepts summary clicks in BOTH places: the root `<summary>` closes the panel, and a `<summary>` whose closest `details.capsule-sub` is inside this hook element and `open` is `preventDefault()`ed and closed through the same primitive; a CLOSED submenu and another instance's submenu keep the native `[open]` path.
That handler drives the view switch: `[data-capsule-drill]` → `setView(dataset.capsuleDrill)`, `[data-capsule-back]` → `setView("model")`, and a `role="option"`/`.capsule-item` inside `[data-view="provider"]` → `setView("model")` WITHOUT `preventDefault()`, so its `phx-click` still persists the choice.
`setView` writes only on change, there is no `phx-click` on the hook element, and nothing stops propagation.
A `toggle` listener records `openRequested` (resetting the model view on a genuine closed → open), and `updated()` — only while `openRequested` — restores a stripped `open`, clears a leftover `closing` and re-asserts the current view; never touch the DOM of a closed capsule there.

### InspectorMessages — stable-key transcript entries

`InspectorMessages` owns entry animation only and never scrolling: mount on a wrapper with a unique DOM `id` and a nonempty `data-inspector-scope` (viewed node + agent/session identity), and `data-inspector-message="<stable-key>"` on each entry.
Keys are opaque strings, not CSS selectors, stable across streamed text/token patches, Markdown re-renders and DOM replacements (never token counts, content hashes or shifting indices); the wrapper is the sole scope boundary.
The mount snapshot and every scope change's complete snapshot are recorded without animation (an empty/missing scope is inert; becoming scoped seeds a baseline), so change the scope and its transcript in the SAME DOM patch.
A scope-local Set remembers keys across removal/reinsertion and node replacement, so only a genuinely new key gets `inspector-message-enter`, duplicates never animate twice, and the history lasts until a scope change or `destroyed()`.
A MutationObserver watches `childList` throughout the subtree plus only the `data-inspector-scope`/`data-inspector-message` attributes, with an idempotent `updated()` reconciliation.
Integrators supply `.inspector-message-enter` CSS/keyframes plus a `prefers-reduced-motion: reduce` guard in `../../css/app.css`; the hook also respects reduced motion in JS, remembers suppressed keys and clears active animations on a live preference change.
An entry's own `animationend`/`animationcancel` removes its class and both listeners (bubbled descendant events ignored); removed/re-keyed entries, scope changes and `destroyed()` release everything — no timers, rAF or polling.
Keep `AgentHistoryAutoScroll` on the OUTER `#agent-history-scroll-<id>`: LiveView accepts one hook name per element.

### AgentHistoryAutoScroll — instant, coalesced stick-to-bottom

While pinned the hook snaps a transcript scroller to the latest content with NO animation — one coalesced `requestAnimationFrame` assigning `scrollTop = scrollHeight`.
The pure decision is `shouldFollowLatest(scrollTop, scrollHeight, clientHeight, threshold?)` with `STICK_TO_BOTTOM_THRESHOLD_PX = 56`: the boundary is inclusive, non-finite geometry follows, and content that fits or an overscroll past the bottom counts as "at the latest".
`pinned` (initially `true`) is re-evaluated only on USER intent — `scroll`, `wheel`, `touchmove`, `keydown` — coalesced onto the next frame; a programmatic write's own `scroll` lands at the bottom, so the pin survives.
While pinned, content growth schedules ONE stick per frame; while unpinned the hook early-returns and DISCONNECTS both observers.
A `ResizeObserver` on the scroller and its direct children re-follows late layout changes (Markdown render, images, an opening `<details>`) and a `MutationObserver` on the scroller (`childList`) re-syncs the observed child set.
Lifecycle: `mounted()` sets the pin, attaches listeners/observers and schedules a stick; `updated()` schedules a stick; `reconnected()` re-derives the pin and re-attaches; `destroyed()` cancels both pending frames and releases every listener and observer.
Load-bearing CSS invariants: `overflow-anchor: none` (the hook owns anchoring), `overscroll-behavior: contain`, `scroll-behavior: auto` (the document sets `html { scroll-behavior: smooth }`) and `min-height: 0`.

### ListEnter — shared list entry animation

`ListEnter` owns the ONE entry animation for server-rendered lists (task cards, conversation rows, process rows) and never scrolls or orders anything.
DOM contract: mount on a LIST WRAPPER with a nonempty `data-list-enter-scope` (e.g. `"<node>|<project>"`) and one `data-list-enter-key="<stable unique key>"` per row, surviving text/token patches and DOM replacements.
Rows genuinely NEW in the CURRENT scope get `motion-list-enter` (keyframes/timings from `../../css/motion.css`'s `motion-slide-in` + tokens; the rule lives in `app.css`).
The pure planner is `planListEnter({scope, previousScope, keys, seen, reducedMotion})` → `{changedScope, seen, animate}`: side-effect free, never mutating the input `seen` (returns a NEW Set), ignoring empty/non-string keys and keeping a key's first occurrence.
The FIRST snapshot (`previousScope` undefined) and ANY scope change are baseline-only (`seen` re-seeded), so a project/node/session switch paints silently, and nothing animates under reduced motion or on an unscoped wrapper (`animate` stays empty while keys are still remembered).
One coalesced `requestAnimationFrame` per mutation burst reconciles (ten appended rows plan once against the final list), a scope change clears any running animation, and detached/re-keyed rows, `animationend`/`animationcancel` and `destroyed()` release the class and its listeners.

### FilePicker — attach-file protocol

The objective editor's "+" control is `#objective-file-attach` (a native `<details class="dropdown dropdown-top">`, a DIRECT child of `.input-controls`); `<summary id="objective-file-button">` is the trigger and `dropdown-content` holds exactly three `<button type="button">` with NO `phx-click`: `data-picker-kind="text"`/`"image"`/`"audio"` with `data-picker-id="objective_file"`/`objective_file_image`/`objective_file_audio`.
ONE hook instance on the `<details>` delegates: a `[data-picker-kind]` click closes the dropdown and pushes `file_pick` `%{picker_id, prompt: <textarea value>, kind}`; other clicks are ignored.
`mounted()` registers ONE shared `picker_result:<id>` handler per unique id; the flow is `ProjectsLive` (local only) → `DirectoryPicker`.
Text success (`%{prompt, block, attached: true, name}`) drives the push-back; image/audio success (`%{attached: true, name, kind}`) has NO `prompt`/`block`, so the textarea is never written.
`cancelled` no-ops, `unavailable` opens the manual fallback, `error` warns and no-ops.
`phx-update="ignore"` push-back (text only): the hook writes `textarea[name="prompt"].value` and dispatches `input` + `change`; append-not-clobber — if the value still equals `this._basePrompt` apply the full `prompt`, else append ONLY `block`.
Manual fallback (all kinds): `unavailable` reveals `#objective-file-manual` (a sibling inside `.input-controls`); confirm/Enter pushes `file_pick_manual` with `_pendingPick = %{picker_id, kind}` captured at item-click.
`closeManual()` never flips `hidden` in the same task — it writes `data-file-manual-state="closing"` and delegates to `closeAnimated` (`.file-manual-input-wrap` → `motion-fade-out`); `openManual()`/`destroyed()` settle an in-flight close synchronously first.
Handlers live on `this`; `destroyed()` removes them from the hook element AND that sibling and `removeHandleEvent`s every `picker_result:<id>`; `this._picking` prevents stacked dialogs.

### StatePersistence — scoped draft storage

`StatePersistence` stores the task draft under `dashboard_state:` + `JSON.stringify([node, token])`, where `node` is `data-node-id` (default `"local"`) and `token = data-task-draft-scope || data-task-draft-project` (a path-only project keeps the exact legacy key; the legacy path key is read for adoption).
`persist_state`, `persist_model_selection` and `clear_prompt` are `handleEvent` payloads; every write stamps `scope_token` through ONE `stamp(state, scope)` and only applies when the payload matches the current scope.
`mounted()` attaches `input`/`change` for `prompt`, `node_path`, `seeds`, `starting_commit` and `model_id`, flushing after a 300 ms debounce; `updated()` re-runs `restore()`; `destroyed()` removes the listeners, clears the timer and flushes, so a late timer can never write through a destroyed hook.
Key shape, adoption order and `EvoDashWeb.DraftScope` ownership → `../CONTEXT.md` § Projects State Persistence.

### BrowserNotifications / DialogModal — authoritative contracts

`../browser_notifications.js` and `../dialog_modal.js` are registered from `../app.js`; their host markup and lifecycle are authoritative in `../CONTEXT.md` (§ BrowserNotifications Integration Contract, § DialogModal Integration Contract).
BrowserNotifications: notifications need an explicit `[data-enable-notifications]` gesture, delivery is hidden-or-unfocused only, approval identity is revalidated at delivery AND click, and only `review_approval_notification` reaches the server.
DialogModal: `dialog_open` opens it and a dismissed dialog pushes `dialog_closed` once; `.modal-box` animates `data-dialog-state="opening"|"open"|"closing"` while `::backdrop` only fades; without an animatable box or under reduced motion teardown happens in the SAME TASK; `destroyed()` is synchronous and restores focus.

### CommitGraph — vertical agent-DAG client

`CommitGraph` attaches to `#commit-graph` (one row per VISIBLE node — commit, stub, folded-run `:gap` — top → bottom) and scrolls INSIDE the panel-bounded `.cg-scroll`; no server round-trips, no list scrolling, NO pan/zoom.
The root renders ONCE and persists; the node-scoped `#commit-graph-body-<node_key>` is swapped wholesale.
ONE `MutationObserver` (`childList` + `subtree`) animates only genuinely-new `[data-commit-graph-anim]` elements (`row` → `.commit-row-enter`, `node` → `.commit-node-enter`, `edge` → `.commit-edge-enter`); a WeakSet instance guard stops re-animation, and the observer is the ONLY trigger.
Hover sync is INDEX-BACKED: one `indexShaMates()` pass over ONE `[data-cg-sha]` query builds `sha → [.cg-row | g.cg-node]` (rebuilt in `updated()`, lazily on a miss), and delegated `mouseover`/`mouseout` toggles `cg-hovered` on both mates.
Owned rows are `role="button" tabindex="0"`: Enter/Space pushes `select_agent` (Space prevented, nested interactive children own their keys); a `:gap` row pushes `toggle_commit_fold` `{fold_key}` and falls through to `select_agent` only through `data-cg-agent-id`; `updated()` reveals a CHANGED selection against `data-cg-selected-id`.
Classes are cleaned on `animationend`/`animationcancel`, observer-removed nodes and `destroyed()`; nothing is added under `prefers-reduced-motion: reduce`; `#commit-graph-error`/`#commit-graph-stale-warning` and every guard are no-ops; the frozen DOM contract lives in `commit_graph_view.ex`'s `@moduledoc`.

### DiffViewer — syntax highlighting + scroll-to-file

`DiffViewer` attaches to `#diff-viewer` (ONE hook because LiveView accepts one hook name per element) and merges two behaviours.
Highlighting: one coalesced `requestAnimationFrame` (`_schedule`); per `.diff-file-section` it reads `data-language` (`c_sharp`→`csharp`, `text`→`plaintext`, else passthrough) and skips unknown languages; each unmarked, non-whitespace `.diff-split-cell` runs `hljs.highlight(code, {language})` in try/catch (a throw leaves plain text) and gets `dataset.hl = "1"`; whitespace-only cells stay unmarked for a later re-check.
Finished sections are remembered in a `_clean` WeakSet and written cells in `_done`; ONE `MutationObserver` invalidates only the section a mutation lands in (mutations inside a `.diff-split-cell` are the hook's own writes and ignored).
`mounted()`/`updated()` only schedule; `destroyed()` disconnects, cancels the frame and drops both WeakSets; no-ops without hljs.
Scroll: `scroll_to_file` `{target_id}` is registered in `mounted()` and scrolls `#main-scroll` to the file section after a 50 ms `setTimeout`, with a `scrollIntoView` fallback.
Vendored highlight.js packs and palette → `../../CONTEXT.md`.

### LegendTooltip — fixed-position legend tips

`LegendTooltip` attaches to `agents_live/tree_panel.ex` legend chips (`data-tip` + a unique id) and appends ONE `position: fixed` `.agents-legend-tip` node to `document.body` (DaisyUI `.tooltip` is clipped by the page overflow containers).
The node is reused for the chip's whole lifetime: `show()` repositions it and arms the entry frame, `hide()` only drops `is-visible` so the CSS opacity transition plays both ways, and `destroyed()` removes it; the class toggle is guarded by a pending-frame handle (no timers).
Mouseenter/mouseleave only.

### Motion foundation (DisclosureMotion + close helpers)

`./disclosure_motion.js` is the ONE motion foundation for exits: durations, easing and keyframes live in `../../css/motion.css`, JS only decides WHEN an exit is over, and no timing is duplicated in JS.
Markup recipes: `phx-hook="DisclosureMotion"` → animated open AND close (a click on the element's OWN `<summary>` while open sets `data-disclosure-state="closing"` and only then removes `open`); `data-disclosure-dismiss` → additionally closes on an outside `pointerdown` or `Escape` (presence opts in; no attribute, no document listener); `closeAnimated(el, {panel, attr, fallbackMs, onComplete})` → the exit primitive for any `:if`-mounted or `<dialog>` node.
`closeAnimated` is idempotent (exactly ONE completion) and completes IN THE SAME TASK under reduced motion, with no animatable panel, or while a previous close already runs; only an `animationend` whose `target` IS the panel finishes an exit (`DISCLOSURE_CLOSE_FALLBACK_MS` 200 ms covers a panel that fires none), a `<dialog>`-shaped root is released through its own `close()`, and everything else loses `open`.
Opening is deliberately CSS-only (`details.motion-disclosure[open] > :not(summary)`), so a patch never re-arms an entry animation, and Enter/Space on the focused summary still closes as an intercepted click.
The hook OWNS `open` after mount: `wantOpen` is seeded from the rendered attribute, kept current by a `toggle` listener, set by an open click, and reconciled against a patch by the pure `planOpenReconcile({domOpen, wantOpen, closing})` → `{wantOpen, action}`.
A browser-owned disclosure's server never writes `open`, so the action is always `"none"`; where the SERVER writes it (`#provider-profile-advanced`), `"readd"` re-asserts the previous frame in the same task while our exit runs, `"readd-and-close"` re-asserts then plays the exit, and `"drop"` removes a stale server `open`.
`destroyed()` removes BOTH element listeners (click + toggle), both DOCUMENT listeners when opted in, and releases a running exit.
Dismissal is pure-decided (`wantsDismissOnOutside({dismiss, open, closing, insideTarget})`, `wantsDismissOnEscape({dismiss, open, closing, key})`): true only for an opted-IN, open, not-already-closing disclosure with an outside pointer target / `key === "Escape"`.
Both gesture listeners sit on `document` in the CAPTURE phase and are ADDITIVE (no `preventDefault`/`stopPropagation`), so a pointerdown inside the element closes nothing and the gesture still lands.
A dismissal sets `wantOpen = false` FIRST and then plays the animated `closeAnimated` exit; Escape afterwards returns focus to the element's OWN summary with `{preventScroll: true}`.
`prefersReducedMotion(win = globalThis.window)` is the ONE guarded `matchMedia` call (`false` where absent) and is published on `globalThis.genesisMotion` next to `closeAnimated`, because `../dialog_modal.js` is vm-sliced as a CLASSIC script and cannot statically import it.
Attribute contracts: `data-disclosure-state="closing"`, `data-window-state="closing"` (workbench `<dialog class="workbench-window">` via `Workbench.closeWindow/1`), `data-capsule-sub-state="closing"`, `data-file-manual-state="closing"`, `data-dialog-state="opening"|"open"|"closing"`, plus `data-motion-want` (SERVER intent) / `data-motion-state` (HOOK state).
Reduced motion never waits: every path tears down in the same task.

### MotionPanel — the one writer of `data-motion-state`

`../../css/motion.css` §4 defines a two-direction panel vocabulary; `./motion_panel.js` (pure) + `./motion_panel_dom.js` (DOM + the `MotionPanel` hook) are its only writer.
Recipe — a panel the server KEEPS MOUNTED and toggles with an assign: `<div id="workspace-panel" class="motion-panel assistant-menu-panel" phx-hook="MotionPanel" data-motion-want={to_string(@workspace_open)} hidden={!@workspace_open} role="dialog">`.
The INTENT is the server's (`data-motion-want`, re-rendered every patch; `null`/absent is a NO-OP so a stripped attribute never moves the panel); the STATE is the hook's (`data-motion-state="opening"|"open"|"closing"|"closed"` plus the `hidden` frame it writes only once an exit SETTLED), held in the hook's own Maps and never in the DOM.
`opening` is both the mount-time entry (an open intent at mount IS the entrance) and the transition out of `closed`; `closing` keeps the panel displayed for its whole exit; a re-entrant open while `closing` continues from its live interpolated frame with no starting frame; repeated intents are idempotent, and a settle completes exactly ONCE (a late `animationend` after the bounded `PANEL_SETTLE_FALLBACK_MS` of 200 ms, or the timer after the event, is inert).
Only an `animationend` whose `target` IS the panel root may settle it, and reduced motion completes in the SAME TASK; every duration/easing/keyframe stays in `motion.css`, the hook writes attributes only, and `.motion-panel[data-motion-state="closed"], .motion-panel[hidden] { display: none; }` is the hooked closed frame.
`data-motion-focus` is the OPT-IN "focus this element when the panel finishes opening" attribute: once the panel SETTLED into `open`, the writer calls `focus({preventScroll: true})` on the first match (it replaces `phx-mounted={JS.focus(...)}` for a mounted panel). A closed mount, an unchanged re-assert and a close never focus, and every DOM capability is guarded.
A node the server REMOVES (`:if`, a streamed row, a `<dialog>`) cannot animate this way — LiveView tears it out in the same frame — so its exit is the `phx-remove` + `JS.hide(transition: {"motion-exit-fade", "motion-exit-visible", "motion-exit-hidden"})` recipe.
The `hidden` frame also makes `phx-click-away` inert while closed, but `phx-window-keydown` is NOT visibility-guarded — so a mounted panel's click-away/Escape must push an IDEMPOTENT close event (`workspace_close`), never the toggle.
Pure inventory: `PANEL_WANT_ATTR`/`PANEL_STATE_ATTR`/`PANEL_FOCUS_ATTR`, the four state constants, `PANEL_SETTLE_FALLBACK_MS`, `wantedOpen`, `hiddenFor`, `initialPanelState`, `planPanelChange`, `completePanelSettle`, `settleWaitsForAnimation`, `isPanelSettleAnimationEnd`.
Decisions are pinned by `./motion_panel.test.cjs`; the writer (armed settle + target filter + bounded fallback, in-task reduced motion, the one-close re-assert that repairs patched markup, re-entrant open, `destroy()`) by `./motion_panel_dom.test.cjs`.

### Persistent Workbench — page bridge and event ownership

`#app-layout` is the common static frame; `#workbench-chrome` owns the hook, and the sibling `#workbench-page-host` contains the routed LiveView and its `#workbench-page[data-workbench-page]` marker.
`workbench_page.js` reads navigation metadata from that marker only in the split frame; omitted values do not inherit from chrome or the previous route.
It sends the nonempty `data-workbench-shell-scope` as `workbench_scope` with `{token}` from the shell hook on committed marker mount or patch, not from URL changes or loading events.
The bridge deduplicates an unchanged token across patches and transient marker removal; reconnect reads the current marker without replaying a previously sent token.
`workbench.css` puts the chrome canvas and routed host on the same named grid tracks of `#app-layout`; the host's inset matches the chrome frame hairline and gutter.
Subgrid carries the tracks through chrome wrappers; on engines without subgrid the structural wrappers use `display: contents` while `.workbench-center` retains a measurable flex box.
The bridge never reparents either LiveView or measures the empty `#workbench-page-slot`; rail overflow and the fixed project-preview snapshot still use their own measurements.
CSS detects the mounted `#workbench-git-diff` in the shell and hides only the routed `#main-scroll`, leaving routed sibling dialogs and portal content outside the hidden scroller.
`SidebarCollapse` owns `data-workbench-sidebar-drawer-open` and `workbench:sidebar-drawer`; Workbench owns `data-workbench-history-drawer-open` and `workbench:history-drawer` for both right drawers; both signals live on `#app-layout`.
Workbench alone reconciles `#main-scroll.inert` from both drawers, the Git diff and the project preview, including after shell updates, routed scroller replacement and routed `inert` attribute resets.
The right drawer keeps its own controls reachable if both drawers are open; dismissing it returns focus to the left drawer's close control when that drawer remains open.
The page owns model retry and palette/workspace close events, `#workbench-project-window-component` owns window `prepare`, `#workbench-git-content` owns Git refresh and diff close even though it is portaled into chrome, and shell `#workbench-projects` owns draft discard.
Shell and portal sections can bubble `workbench:section` to the common frame without changing their LiveView event owner.
`Workbench.handleSection/1` (registered as the arrow `onSection`, so `this` stays the hook) routes every `workbench:section` signal through the SAME probe as `updated()`: unchanged inputs take the cheap repair path instead of the shell sweep.
Only the project-preview handoff timeout forces the sweep, dispatching `workbench:section` with `workbenchForce = true` because its overlay and the center's `inert` derive from `previewTab` and no section patch marks the end of the handoff.
Node hook tests drive both drawers, marker/scroller replacement, cross-root targets, and settings/dock/focus behavior; rendered geometry and real LiveSocket navigation are outside those DOM-seam tests.

### Workbench dock signature — a tab switch never rebuilds the right docks
`workbench_page.js` owns the ONE page-field key list: `DOCK_SIGNATURE_KEYS` is `PAGE_DATASET_KEYS` minus `DRAFT_DATASET_KEYS` (`workbenchDraft`, `workbenchDraftProject`, `workbenchDefaultDraft`), derived by filter, never by per-call conditionals.
`dockSignatureInputs/1` feeds the probe signature, so the three draft-only fields never dirty the shell sweep — the server's `Overview.default_draft_path/1` returns nil as soon as the URL names a tab, so every tab switch rewrites them while the node, project and Git scope stay put.
`workbenchPageInputs/1` keeps the full field list for page identity, and `draftSignatureInputs/1` is the draft-only list `Workbench.syncDraftInputs/1` compares so a draft-only patch costs exactly its own consumers (`captureTab`, `renderTabs`, `renderHistory`, `maybeOpenDefaultDraft`).
`dockScopeSignature`/`sameDockScope` (`workbench.js`, pure) is the narrower DOCK scope — node, project path, project point, History pending flag, Git refresh scope and target — and the ONLY input allowed to re-decide an open right dock.
A sweep whose dock scope is unchanged calls `syncHistoryPanel(animate, {scopeChanged: false})`: open flags, the reserved width node, the applied panel state, the content visibility and the recorded scroll view all stay, and only `panelHost.apply` re-asserts server-reset markup.
The cheap path's single dock repair is `panelMarkupReset/0` (property reads only): when the server-rendered `hidden` + `data-panel-state="closed"` collapsed a dock the hook holds open, it re-runs `syncHistoryPanel(false)`; a clean patch spends no geometry.
A `workbench:section` patch with unchanged inputs therefore never reloads the Git pane (`syncGitStatus` refreshes only for a new `#workbench-git-content` element or a changed refresh scope) and never closes, re-animates or re-scrolls History.
Dock availability stays keyed on the project path alone (`available = !pending && Boolean(this.project)`), never on a draft field.
Pinned by `./workbench.test.cjs` (key list, dock signature/scope, tab-only dock preservation, Git dock reload, section probing) and `./workbench_navigation.test.cjs` (scoped page observer, preview-timeout sweep).

### Workbench right panel — hidden by default, animated, server-driven search

`#workbench-history` and `#workbench-git` are `aside.workbench-history` siblings the server renders with `hidden` **and** `data-panel-state="closed"`; the DOM half (`./workbench_panel_dom.js`) owns the attribute from then on.
Exactly three states — `closed` (the aside carries `hidden`), `open`, `closing` (exit running, `hidden` already absent).
The pure decisions stay in `./workbench_panel.js` (`initialPanelState/1`, `planPanelRequest/2`, `completePanelClose/1`, `isPanelCloseTransition/2`, `panelCloseWaitsForTransition/2`, `panelOpenNeedsStartFrame/2`, `PANEL_TRANSITION_PROPERTY`); the DOM half is `createPanelHost(reducedMotion)` → `{apply(panel, wantOpen, animate), destroy()}`, owning the per-panel state map, the forced start frame and the armed close.
`workbench_history.js` calls `panelHost.apply/3` from `syncHistoryPanel/2`, and `workbench.js` calls `panelHost.destroy()` on teardown.
`genesis-workbench.history` / `genesis-workbench.git` in `sessionStorage` remember explicit desktop choices only (`true` opens on a desktop mount, anything else is closed), with no default-open or `/assistant` special case.
Crossing below 1280 px dismisses the desktop dock without changing either preference; focus moves to the dismissed panel's toggle only if its content or shared resize handle held focus.
A new narrow shell always starts closed, including same-project LiveView remounts; explicit drawer open/close and Escape are shell-local and do not write either desktop preference.
Opening removes `hidden`, re-asserts `data-panel-state="closed"` and forces ONE synchronous style+layout pass at that collapsed geometry (`settleDisplayedLayout` = `void panel.offsetWidth`) before flipping to `"open"` in the SAME task; the flush is ONE mechanism, never flush + frame schedule.
Re-opening during `closing` continues from the live interpolated style with NO flush and cancels the pending hidden-marking; a mount seed (`animate` false), a resize or the overlay drawer switch apply in-task without animating, and `prefers-reduced-motion: reduce` opens and closes in the same task.
Closing sets `"closing"` and finishes on the `transform` `transitionend` for that same aside (opacity/flex-basis/padding fire their own events) or on the bounded `PANEL_CLOSE_FALLBACK_MS` (300 ms) timer, then sets `hidden` + `"closed"`; a close completes exactly once.
During a shell sweep, `syncHistoryPanel/2` re-applies each panel's intended state (repairing `hidden`/`data-panel-state` morphdom resets in the same task) without restarting a running close or re-animating a stable open; the FIRST sync (`panelReady` false) only seeds the state, so a stored open preference plays no entrance on page load.
Invariants: `aria-expanded` on `#workbench-history-toggle` / `#workbench-git-toggle`, `#workbench-history-overlay` + `#workbench-right-resize`, the drawer-vs-docked split (`<1280 px` overlay drawer with `data-workbench-history-drawer-open`), the center column's `inert` while the drawer or a project preview is up, and the `workbench:history-drawer` event.
The query, project filter, status filter and kind control are ordinary server-rendered live-component controls: the hook never filters rows, writes `#workbench-history-project` or toggles `[data-workbench-more]`; `renderHistory/0` only marks the row whose window is open (`data-workbench-open` → `is-current`).
Pinned by `./workbench_panel.test.cjs` and `./workbench_panel_dom.test.cjs`; `Workbench`'s own patch-sync probe → `../CONTEXT.md` § Workbench Patch-Sync Probe.

### History continuity across workbench shells

While `#workbench-page[data-workbench-history-scope-pending="true"]` waits for a verified task project, an already-open History dock on the same node keeps its desktop width through the existing panel host, even with no project yet.
The reservation is not a drawer: History content is invisible, the aside and History controls are inert, and a still-focused dock control yields to an available shell control rather than reclaiming focus when the scope arrives.
The reservation ends if the node or breakpoint changes, History closes, or the marker clears without a project; a fresh pending shell never reserves space from the saved open preference alone.
On a matching scoped result the panel stays open without a close/reopen cycle; the hook never supplies a project or History rows.
`workbench_history.js` passes one in-memory scroll offset between adjacent Workbench shells (including Back/Forward) or across same-shell pending patches, keyed to the confirmed node, project, History kind, project filter, status and query.
The handoff stores neither rows nor filters and writes no browser storage or history state; a different confirmed scope/view or an unavailable scroller discards the offset.
`#workbench-history-rows` restores only once visible and settled, waits for ordinary server-owned paging if more rows can make the offset reachable, and clamps only when there are no more pages.
User scroll intent or filter edits cancel a waiting restore; explicit Load more remains the server's action and does not itself cancel restoration.

### Workbench sidebar widths and navigation lifecycle

`Workbench` owns the two bounded expanded widths on `#app-layout` (`--workbench-left-width` 256 default / 192–480, `--workbench-right-width` 336 default / 264–640, center minimum 480) and the resize handles' numeric ARIA, without owning the collapsed width or mobile drawer (`SidebarCollapse`).
A fresh mount reads `genesis-workbench.sidebar-widths` from localStorage; a morph uses the hook's current preference (including a live drag), and only drag end or keyboard resize persists it.
The hook uses the shell's viewport width from mount and resize, not a shell layout measurement, to clamp widths without first laying out fallback widths.
Every `sync()` re-asserts the two properties, numeric ARIA and any active drag marker before the patch's sweep decision or any downstream geometry; peer values already in place are not rewritten.
Overflow is measured after the dock state on a sweep, and on a no-sweep morph only when widths needed repair or the rail/control was replaced; a rail-local `ResizeObserver` also handles actual size changes.
The observer follows the current rail and disconnects on teardown, and width continuity depends on shell lifecycle, never navigation loading events, task keys or delayed focus.
The left mobile drawer below 1024 px and the right overlay below 1280 px use CSS widths independent of saved desktop widths.

### Workbench tab strip — pure tab store, preview/pin, overflow and Alt+Arrow

`./workbench_tabs.js` is the PURE tab store (`MAX_TABS_PER_PROJECT = 40`, `TAB_BASE_URL`, `alwaysPinned/1`, `tabKey/4`, `tabGroup/1`, `sameScope/2`, `tabsForProject/4`, `safeHref/2`, `restore/2`, `openTab/3`, `pinTab/2`, `closeTab/3`, `cycleTab/6`, `activate/2`), with no dependency on the DOM, storage or timers.
A task has ONE key per node and task id, independent of its project membership and exact `/tasks?task=…`, `/agents?task=…`, `/review/:id` or `/review/:id/commit/:sha` href; global `/agents` without a task id stays outside the task tab store.
A focused Agents view confirms only when the layout publishes the matching `data-workbench-page="agents"`, task id and node; project and title attributes must describe that task (omit unknown values so the hook retains stored scope and metadata).
`restore/2` reads `sessionStorage` data from `genesis-workbench.tabs.v1`, validates destinations, normalizes legacy keys and scopes, and collapses task aliases while retaining known scope and pin state alongside the latest valid exact href.
`tabsForProject/4` (optional mapping), close-neighbour selection and cycling share the same stable group order: project (including settings), task, chat (including Assistant and drafts), diff, then other; eviction order uses insertion age.
A routed `/projects/settings?project=<VCT point>` tab is pinned and identified by the exact decoded point and node, not its resolved path or panel; its exact href is preserved.
The authoritative server snapshot in the split frame is the `#workbench-page[data-workbench-page]` marker under the routed host; only an attached legacy layout falls back to the layout dataset when its marker is absent.
A confirmed route can publish a differing `data-workbench-project` (absolute resolved checkout path) and `data-workbench-project-point` (exact VCT point) on that same snapshot; together they let the rail and overflow display ordinary path-scoped views and the exact point's settings and drafts, with the same membership for close neighbours and Alt+Arrow cycling.
An absent or mismatched pair leaves the exact-scope rail intact; the relationship is display-only, never inferred from sidebar rows or stored tabs, and does not relabel storage or mix two points on the same path.
VS Code semantics: ONE reusable preview tab per stored project scope — opening a `task`/`chat` view that is not already open REPLACES that scope's preview AT ITS POSITION; `draft`, `project`, `settings`, `assistant` and the client-only Git `diff` view are ALWAYS pinned; an already-open key (or same kind + href) is updated and selected, never duplicated; pinning is ONE-WAY.
Cap eviction order per project: the oldest PREVIEW tab, else the oldest tab that is neither the active tab nor a `draft`, else the oldest non-active tab; the ACTIVE tab is never evicted.
`closeTab/3` returns `{tabs, closed, focus}` — the close only closes the VIEW (never cancels a task or ends a session), navigates to the right neighbour, else the left, else the project home (`projects?wb_home=1[&project=…]`), and still pushes `discard_assistant_draft` for an explicitly closed `kind: "draft"` tab.
`workbench_rail.js` builds `div.workbench-tab[data-tab-key]` (`.is-current` when confirmed active, `data-preview="true"` on a preview) > `a.workbench-tab-link` (`aria-current="page"`, `span.workbench-tab-link` for the diff view) + `button.workbench-tab-close[data-workbench-close-tab|data-workbench-close-git-diff]`, with the duplicate-title `.workbench-tab-instance` suffix, the `signature` memo, guarded focus restoration and `scrollIntoView` on the current tab.
Rail and overflow expose `data-tab-group` and `data-tab-group-start="true"` at a group boundary after the first group.
A rail or overflow item or the actual clicked history row can expose `data-tab-pending="true"` while a destination is in flight; pending links use `aria-busy`, only a confirmed selection uses `aria-current`, and history task rows remain current across review and commit variants.
A preview link's `title` appends `data-workbench-keep-open` (fallback "Keep this tab open") and the same text lands in its `aria-description`; `data-workbench-next-tab`/`data-workbench-prev-tab` feed `#workbench-tabs`'s `aria-description`.
KEEP-OPEN = MIDDLE CLICK only (`mousedown` + `auxclick` with `button === 1` over `.workbench-tab`): it prevents the autoscroll/new-tab default, pins through the store and re-renders WITHOUT navigating; there is deliberately no double-click gesture.
OVERFLOW: the server renders `#workbench-tabs-overflow` (`details.workbench-tab-overflow`, `phx-update="ignore"`, `hidden`) with an empty `#workbench-tabs-overflow-list` inside `.workbench-create-menu`; `syncTabOverflow/1` reveals it only while the rail actually scrolls (`scrollWidth > clientWidth + 1`), and `renderOverflowTabs/0` fills one `.workbench-row` link per STORED tab of the current project (`data-workbench-tab-overflow-key`, `aria-current="page"` on the active one; the non-navigable Git diff is not listed).
The overflow closes on selection, on outside click (the existing `#workbench-create` document handler) and on Escape; its `toggle` rides the existing `capture: true` listener because native `toggle` does not bubble.
Alt+ArrowRight / Alt+ArrowLeft cycles this project's tabs (wrapping) ONLY from inside `#workbench-tabs` or the overflow menu, with no other modifier and outside editable controls.
`workbench_navigation.js` coordinates the pending intent and its exact href across LiveView mounts and patches; loading-stop is not confirmation, and delayed keyboard focus requires an owned confirmed destination with no intervening user focus or navigation.
A default draft opens only on an eligible confirmed overview (the server exposes its exact same-origin Assistant draft URL as `data-workbench-default-draft` on `#workbench-page`), after restoration shows no tab for its project scope.
The auto-open is one-shot for that entry, respects existing/restorable rail tabs, explicit routes, Back/Forward and deliberate last-tab close, and opens an unsent draft without creating a server session.
The left sidebar does not enumerate open tabs; project shortcuts' `is-current`/`aria-current` are SERVER-rendered and an unmodified click normally restores a safe active (or last) scoped tab.
From Workspace Settings or the row's own overview URL, the shortcut excludes Settings from restoration: it can restore another scoped tab, otherwise the real overview link owns navigation (including its same-root patch) and an exact unchanged overview does not navigate again.
The pinned Settings tab remains available in the rail after leaving it via a workspace shortcut.

### Workbench settings window — global settings, not a project tab

`#workbench-settings-window` and its iframe stay with chrome across routed LiveView replacements; closing removes the iframe `src` and pushes `retry_model_selection` only to the current page containing `#dashboard-root[data-task-draft-scope]`.
`WorkbenchWindow` mounts on `#workbench-window-content`; the compact navigation and `data-workbench-preference` controls belong to `/settings/window`, not `/projects/settings`.
The hook folds the compact menu on Escape, forwards an unhandled Escape to the same-origin parent, and applies theme, locale, and accent preferences.
The shell accepts the close message only from its own settings iframe and reads the stored accent on sync and storage events.
Full-page settings navigation does not use an iframe or depend on `WorkbenchWindow`.

### Project shortcut context menu — one server menu, two actions

`#workbench-project-menu.workbench-project-menu[role="menu"][hidden]` is rendered ONCE inside `#workbench-projects` and is absent on history-only pages, so the hook looks it up per use (`projectMenu()`) instead of caching the node.
Rows are `div[data-workbench-project-row]` carrying `a.workbench-project-link` (`data-workbench-project`, `data-workbench-project-point`, `data-workbench-project-name`, `data-workbench-node`, `href`), where the workspace POINT is the row's identity and the project path is its alias.
Opening resolves that dataset through the pure `menuTarget(dataset)` and copies the result onto the menu element; a row that predates points resolves both the project and the point to its path.
The `open` item receives the row link's href and clicks that anchor; the `settings` item copies the row's exact server-rendered settings anchor (href and LiveView link attributes) and navigates natively, or stays hidden if the row has no settings anchor.
Dismissal is one shared handler on `document` `pointerdown` AND `click` (outside the menu), Escape, and a `capture: true` window `scroll`; resize dismissal rides the EXISTING `onViewportResize`/`onResize` handlers because a second `window` `"resize"` listener would break the test fixture's name-keyed listener map.
Keyboard: `projectMenuKey` runs first in `onKey` — while open, ArrowUp/ArrowDown wrap, Home/End jump, Escape closes and returns focus to the row link, Tab closes and falls through, and Enter/Space are never intercepted; while closed, `ContextMenu` and Shift+F10 on a focused row open the menu at the row link's rect.
Geometry, identity and index maths are pure in `./workbench_menu.js`: `placeMenu({x, y, width, height, viewport, margin})` flips on strict overflow then clamps per axis, `nextIndex(index, count, delta)` wraps, and `itemIndexFor(key, count)` answers Home/End.
The menu writes only `hidden`, `dataset`, position styles and the destinations' link attributes; geometry and identity are pinned by `./workbench_menu.test.cjs`, and native navigation, keyboard handling and dismissal by `./workbench.test.cjs`.
Because those coordinates are VIEWPORT pixels from the cursor, `#workbench-project-menu` must be styled `position: fixed` (an absolute/transformed ancestor would shift a clamped menu).

### WorkbenchProjectPreview — bounded handoff cache + release()

`./workbench_project_preview.js` keeps the last rendered `#main-content` snapshot of each project for the visual handoff while its live view mounts; `MAX_WINDOWS = 2` because only the project being LEFT is handed off.
Recency is Map insertion order (a hit is a `delete` + `set` touch), and an insert or an over-full cache evicts the OLDEST entries, never the entry just inserted.
`projectPreview.release()` clears a pending handoff, empties the cache and removes the shadow-DOM host (a later `remember()` re-creates it and re-clones the stylesheets); `workbench.js`'s `destroyed()` calls it UNLESS `document.body` carries `data-workbench-project-switching`.
Only sidebar project shortcuts start the preview handoff; the fixed overlay fits the live `#main-scroll` rectangle without scaling, and regular task-tab, history and review routes do not use it.
The preview handoff is local to the overlay; LiveView navigation and patches do not use document-level View Transitions.
The fixed host is `#workbench-project-preview` (`hidden`, `inert`, `aria-hidden="true"`, open shadow root); the pure planning (`touch`/`keysToEvict`/`store`) is pinned by `./workbench_project_preview.test.cjs`.

### WorkbenchGitHub — footer Issues click routed to the GitHub owner

`WorkbenchGitHub` is attached to the Source-Control footer Issues button (`button.workbench-row.workbench-git-github-issues`), which carries `data-github-push-target` naming the GitHub owner component (`#workbench-github-owner`, the element owning `dialog#github-issues-modal`) instead of a `phx-click`, because the button lives inside `#workbench-git` and its own component does not handle `open_github_issues`.
ONE click listener on the hook's own element resolves the selector via the pure `githubPushTarget(dataset)` and dispatches through `this.pushEventTo(target, "open_github_issues", {})` to the component owning that target; a missing, blank or non-string attribute, or a selector matching nothing, pushes nothing.
The listener is bound in `mounted()` and idempotently re-checked in `updated()`, re-bound by `reconnected()` only when the binding flag was cleared, and removed in `destroyed()`; there is no timer and no `preventDefault()`.

### Server→client push_event patterns

Server `push_event(socket, "name", payload)` reaches the client two ways.
`this.handleEvent("name", cb)` inside a hook is hook-level (lives until destruction, survives reconnects) and receives the payload: `scroll_to_file`, `picker_result:<id>`, `persist_state`/`persist_model_selection`/`clear_prompt`, `task_notification`, `dialog_open`, `desktop_quit_closed`, `guide_highlight`/`guide_cleared`, `workbench_project_window_close`.
`window.addEventListener("phx:name", ...)` sees LiveSocket's `CustomEvent("phx:" + event, {detail: payload})`, so `e.detail` is the payload: `phx:update_check_requested`, `phx:update_download_requested`, `phx:update_apply_requested`, `phx:page-loading-start/stop`, `phx:live_reload:attached`, `phx:before-navigate`, `phx:navigate`.

## Constraints

- **No double-fire**: every control whose behaviour this directory owns (DirectoryPicker Browse buttons, FilePicker items, CapsulePanel roots/submenus, DesktopTitlebar controls, DialogModal dismiss controls, Workbench tab/close/window controls) carries the hook ONLY; adding a `phx-click` to the same control is either a crash or a double action. Server-owned choices keep their `phx-click` and the hook must not `preventDefault` them (CapsulePanel provider options).
- **`workbench.js` stays ONE module**: it is a single legitimately-large state-machine hook (~1250 lines) whose helpers share one hook instance, so it is not a split candidate and the one-module-per-hook rule applies as written.
- **NOT colocated**: there are ZERO `.exh` files, so `colocatedHooks` from `phoenix-colocated/evo_dash` resolves to an empty object; the only inline hook objects are `TauriDetect`, `PathAutocomplete`, `ClipboardCopy`, `AutoClearFlash`, `PlatformDetect`, `FocusInput` and `PaletteList` in `app.js`.
- The modules export proper ES modules: `export default` plus every named pure helper listed in the sections above (`closeAnimated`, `prefersReducedMotion`, `planListEnter`, `shouldFollowLatest`, `guideClientId`, `chromeState`, `isDragTarget`, `createPanelHost`, `settleDisplayedLayout`, `githubPushTarget`, `shouldPush`, the `Workbench` trio and the tab-store functions).
- **Mobile sidebar toggle**: `#sidebar-mobile-toggle` and `#sidebar-overlay` (in `layouts.ex`) are wired by `SidebarCollapse`. On mobile (`window.matchMedia('(max-width: 1023.98px)')`) the hamburger opens the sidebar (removes `-translate-x-full`, shows the overlay by removing `opacity-0`/`pointer-events-none`, locks body scroll with `overflow-hidden`), an overlay click closes it, nav-link clicks inside close it (event delegation on the sidebar, survives morphdom re-renders), and `updated()` re-applies the mobile state after patches. Mobile state lives in `this.mobileOpen`; on desktop the mobile handlers no-op behind `isMobile()`.
- **`SidebarCollapse` sync is probe-guarded**: the collapse sweep (four `querySelectorAll` walks plus class writes) runs only when the pure probe `collapseSyncNeeded(state, collapsed)` reports disagreement. Probes: the applied state, `data-sidebar-collapsed`, the width class (`w-16`/`w-60`), a wrong-state `.sidebar-label`, `.sidebar-collapsed-only`, `[data-sidebar-task-link]` and the collapse toggle's chevron class; a MISSING probe element counts as fine, and label/row families are probed with `:not(...)` because they also live in dynamic lists. The icon swap is a non-destructive `classList.replace(from, to)`, `applyMobileState()` runs on every patch, only the desktop sweep is gated, and the probe is pinned by `./sidebar_collapse.test.cjs`.
- **Sidebar dropdown dismissal (outside click + collapse)**: the three sidebar `<details>` dropdowns (theme, language, node selector) only close on their own `<summary>` click, so `SidebarCollapse` closes every open `details[open]` descendant on a document-level outside click (listener added in `mounted()`, removed in `destroyed()`) and whenever the sidebar is collapsed. Clicks inside an open dropdown's content are excluded, opening one dismisses the others, and `closeOpenDropdowns()` is scoped to the aside and uses `removeAttribute('open')`.
- **`SetLocale` is NOT a JS hook** — it is the server-side on-mount hook `EvoDashWeb.LiveHooks.SetLocale` (`lib/evo_dash_web/live_hooks/set_locale.ex`).
- **AdaptiveInput layout**: it measures natural content height, writes the inline `height` unconditionally, and flips the closest `.input-layout`'s `data-layout` to `"expanded"` once that height exceeds the compact cap (no internal scrollbar while growing), back to compact with ~1 line-height of hysteresis; it mirrors `TaskFormComponents.layout_for/1` (>1200 code points or >32 lines → `"expanded"`). The server only SEEDS `data-layout` (client authoritative afterwards, no per-keystroke event); expanded mode keeps `.input-controls` pinned at the card bottom because the textarea scrolls internally. `phx-update="ignore"` → a MutationObserver on `.input-layout` (`attributeFilter: ['data-layout']`) re-asserts the client layout after a server re-seed, and the write is equality-guarded (Known Issues). It handles the `"clear_prompt"` push (empty value, re-run the pass, clear `task_prompt` in `dashboard_state`) and mirrors `data-placeholder` onto `placeholder`. One coalesced `requestAnimationFrame` (`_scheduleApply`) per patch burst, cancelled in `destroyed()`.
- **AdaptiveInput `--app-vh` sync**: `mounted()` binds `resize`+`scroll` on `window.visualViewport` (guarded on `'visualViewport' in window`) writing `--app-vh` on `document.documentElement.style` (initialized once, removed in `destroyed()`), consumed by the `@media (max-width: 640px)` rules of `css/app.css`; without visualViewport the var stays unset and CSS falls back to `100dvh`.
- **AdaptiveInput placeholder mirroring (`data-placeholder` is the LIVE channel)**: the textarea is `phx-update="ignore"`, so LiveView re-merges only `data-*` attributes and `updated()` never fires for it. `_syncPlaceholder()` writes `this.el.placeholder = this.el.dataset.placeholder || ""` behind an equality guard on mount, at the top of `_apply()` and from a MutationObserver (`attributeFilter: ['data-placeholder']`, disconnected in `destroyed()`). Never move the hint back to `placeholder`-only.
- **CommitGraph renderer drift**: a node `<g>` carries geometry on its child shapes, never on a `transform` attribute; the hook ignores `#commit-graph-error`/`#commit-graph-stale-warning` and no-ops on every guard.

## Tests

Run one file with `node --test apps/evo_dash/assets/js/hooks/<file>.test.cjs`, or every asset test with `node --test apps/evo_dash/assets/js/*.test.cjs apps/evo_dash/assets/js/hooks/*.test.cjs apps/evo_dash/assets/css/*.test.cjs` from the repository root.
Pure blocks are sliced through `node:vm`: `workbench_tabs` (identity migration and aliases, isolation, group order, preview/pin, 40-tab eviction, restore, wrapping cycling, totality), `workbench_menu` (placement flip/clamp sweep, index wrapping, target resolution), `workbench_panel`, `list_enter`, `sidebar_collapse`, `workbench_project_preview`, `workbench_github`, `disclosure_motion`, `motion_panel`, `adaptive_input` and `workbench_navigation_plan`.
`disclosure_motion.test.cjs`, `workbench_panel_dom.test.cjs` and `motion_panel_dom.test.cjs` also drive the SHIPPED hook/DOM halves (one-close re-assert, capture-phase dismissal, Escape focus restore, start-frame flush, in-task reduced motion, bounded fallback, timer release).
`adaptive_input`, `file_picker`, `legend_tooltip`, `capsule_panel` and `inspector_messages` drive the real hooks; `workbench_navigation` covers width/ARIA repair, replace-root mounts, drag, breakpoint dismissal and preference isolation; `desktop_titlebar` covers `chromeState`, `isDragTarget` and the never-hide regression.
Native scroll/paint timing and middle-click pinning are not covered.

## Known Issues

- **LiveView 1.2 `phx-hook` accepts exactly ONE hook name per element.** The ENTIRE attribute value is looked up as a single hook name (no whitespace splitting), so space-separated multi-hook lists silently attach NOTHING and log `unknown hook found for "..."`. Merge behaviours into one hook instead (which is why `DiffViewer` combines syntax highlighting AND scroll-to-file).
- **`AdaptiveInput.measureAndApply` height write must be UNCONDITIONAL — never "skip when unchanged".** The `applyLayout` `data-layout` equality guard is load-bearing, but no observer watches the height write, so it must always write `ta.style.height = scrollHeight + "px"`. A `prevHeight` skip-guard makes the compact box oscillate between two heights per keystroke.
- **MutationObserver fires on same-value attribute sets — the `AdaptiveInput` equality guard is MANDATORY.** Chrome fires the callback even when an attribute is set to the value it already holds, so `applyLayout()` writing `data-layout` unconditionally re-triggers the observer mounted on `.input-layout` → `observer → write → observer`, an infinite synchronous microtask loop that pegs the CPU. The guard (`if (layoutEl.dataset.layout !== layout) layoutEl.dataset.layout = layout;`) makes the cycle terminate in ≤2 firings.
