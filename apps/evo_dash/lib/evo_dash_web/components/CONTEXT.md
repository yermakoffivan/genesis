# UI Components

## Intent

Reusable Phoenix function components and layout templates for the EvoDash web interface — the presentation layer, organized by domain concern.
Function components are presentational: assigns in, HEEx out, with state and events owned by their hosting LiveView or LiveComponent.
Stateful LiveComponents own their own event targets and scoped async work, including the routed workspace editor, GitHub owner and Git pane.

## Routing Table

- `layouts/` → `root.html.heex` (document shell, theme and locale scripts) and `chrome_frame.html.heex` (persistent Workbench chrome and its slots) — `layouts/CONTEXT.md`.
- `agents_components/` → `CommitGraphView` + `commit_graph/{geometry,fold}.ex`, the temporal left-panel agent DAG: layout rules, frozen DOM markers and per-render cost — `agents_components/CONTEXT.md`.
- `review_components/` → `DiffViewer`, `Header`, `Actions`, `RepoCards`, `Stats` + the review render caps and msgids — `review_components/CONTEXT.md`.
- `settings_components/` → `CategoryMetadata`, `SettingCard`, the `provider_profiles/` family, `ProviderProfileFields`, `ProviderWizard`, `ChatGPTSignInPanel`, `CustomAgentsEditor`, `CustomToolsPanel`, `ModelSelectionEditor`, `Sidebar`, `SearchResults`, the Save/Section/Card/Footer blocks — `settings_components/CONTEXT.md`.
- `task_card_components/` → the card's helper submodules (`ResultRender`, `Options`, `Repos`, `Archive`, `Errors`, `Session`, `Workspace`, re-exported as `EvoDashWeb.TaskCardComponents` delegates) + the SUMMARY-map/`detail` contract, the workspace presentation, the card caps and msgids — `task_card_components/CONTEXT.md`.
- `project_components/` → `Palette` (menu/path/create forms, `filter_projects/2`), `ProjectSettings` (name/description + ordered member editor, primary-member `genesis.toml`/dev commands), `Workspace` (pure total readers over one flat workspace entry) + the palette's client-side wiring — `project_components/CONTEXT.md`; `project_components.ex` re-exports every public name.
- Cross-cutting rules live in this file's Local section: §Workbench chrome, §Task Form, §Shell/sidebar/scroll topology, §Render Cost Map; their JS/CSS half → `../../../assets/CONTEXT.md`.

## API Surface

### Modules

Modules whose whole contract is a child file: `ProjectComponents` (palette, workspace settings) → `project_components/CONTEXT.md`; `SettingsComponents` → `settings_components/CONTEXT.md`; `ReviewComponents` (incl. `page_tabs/1` and `archive_review_section/1`) → `review_components/CONTEXT.md`; `TaskCardComponents.task_card/1` → `task_card_components/CONTEXT.md`; `AgentsComponents.CommitGraphView` → `agents_components/CONTEXT.md`; `WorkbenchActiveTasks` and `WorkbenchComponent` → §Workbench chrome below.

| Module | File | Contract |
|--------|------|----------|
| `EvoDashWeb.CoreComponents` | `core_components.ex` | Phoenix 1.8 blocks `flash/1` (three kinds), `button/1`, `input/1`, `header/1`, `table/1`, `list/1`, `icon/1` (hero + `brand-*`), `tabs/1`, `collapsible_card/1`, `show/1`/`hide/1`, `translate_error/1`/`translate_errors/2`; `flash_group/1` and the theme toggles live in `layouts.ex`; no `show_notification`/`toggle_dropdown`/`focus`/`close_parent` JS command exists. |
| `EvoDashWeb.GitHubComponents` | `github_components.ex` | Presentational `issues_modal/1` (`#github-issues-modal`, outside the Git pane), with `open`/`closed`/`all` filters, per-row `github_fix_issue`, the inline `#github-fix-error` alert (`fix_error` attr), and public `error_message/1`. |
| `EvoDashWeb.WorkbenchGitHubOwner` | `workbench_github_owner.ex` | Routed-page adapter (`workbench-github-owner-adapter`) that resolves the selection to a checkout and passes the node, project, detection path and launch assigns to `WorkbenchGitHub`; `refresh/0` requests a fresh checkout resolution for the page. |
| `EvoDashWeb.WorkbenchGitHub` | `workbench_github.ex` | The routed page's single GitHub state owner (`#workbench-github-owner`), handling upstream detection, the issue list and filters, the modal, and the fix flow through `ProjectsLive.FixIssue`, and rendering the Git pane portal with its status assign. |
| `EvoDashWeb.WorkbenchTopBar` | `workbench_topbar.ex` | Pure selection helper `resolve_selection/4`; it renders no markup and owns no recents, reads or GitHub state. |
| `EvoDashWeb.WorkspaceFacts` | `workspace_facts.ex` | The ONE total reader of a workspace run's facts (`workspace?/1`, `point/1`, `name/1`, `members/1`, `primary_id/1`, `member_count/1`, `multi_repo?/1`, `result_repos/1`, `repo_entries/1,2`, `any_changes?/1`, `vct_root_commit/1`, `context_point/1`, `pausable?/1`, `legacy_virtual_node?/1` and siblings) over a summary map, a `%EvoGit.TaskInfo{}`, a decoded opts list, a result envelope or nil — shared by the card, Tasks, Review, Export and the Assistant (`../CONTEXT.md` §Workspace runs). |
| `EvoDashWeb.ComposerComponents` | `composer_components.ex` | `composer/1` (`.workbench-composer[data-composer-kind]`, required `kind` `"assistant"`/`"task"`) wraps `composer_surface/1` (`.workbench-composer-surface` around `.workbench-composer-editor` — `:editor`, `editor_tag`, `editor_class`, `editor_attrs` — plus optional `:before_toolbar` sidecars and a `:toolbar` in `.workbench-composer-toolbar`); callers own form, events and hooks. |
| `EvoDashWeb.TaskFormComponents` | `task_form_components.ex` + `task_options_components.ex` | `task_form/1` owns the two-layout objective editor plus its inline New Task options, and its `workspace_entry` attr renders the read-only roster `#task-form-workspace-members`; `task_options_tab/1` forwards to `TaskOptionsComponents` — §Task Form below. |
| `EvoDashWeb.ArchiveComponents` | `archive_components.ex` | `archive_count_line/1` (the ONE shared count/exhaustion line), `archive_details/1` (paged envelope) and recursive `archive_tree/1`/`archive_tree_node/1` over `EvoDashWeb.ArchiveHelpers` (`../archive_helpers.ex`); caps → §Blob Caps below, helper internals → `../evo_dash_web/CONTEXT.md`. |
| `EvoDashWeb.AgentsComponents` | `agents_components.ex` | Recursive `agent_tree/1` with connector lines and pending/running/waiting status helpers. |
| `EvoDashWeb.RemoteGateComponents` | `remote_gate_components.ex` | Shared SSH-remote gate `remote_connection_gate/1` + public `gate_active?/1`; ⚠️ call it fully-qualified with the assigns map — the declarative form mangles node-name resolution. Gate truth table → `../evo_dash_web/CONTEXT.md` §SSH Remote UX. |
| `EvoDashWeb.ProcessComponents` | `process_components.ex` | `/processes` UI: `status_badge/1`, `execution_row/1` (`entering` → `process-row-enter`, one `DateTime.utc_now/0` per row, summary `<tr>` carrying `data-list-enter-key`), `execution_details/1`, `compact_rows/1`, `confirm_modal/1` (reason-required form). Pause renders only for `status == :running and live?`, Resume only for `:paused and live?`, both OS signals (SIGSTOP/SIGCONT) unrelated to task pause; `:builtin` rows render `—` and no controls. Fields come from the private total `field/2` (never dot-access or `record[:key]` — `%EvoGit.ProcessManager.Execution{}` has no Access). |
| `EvoDashWeb.ProjectGit` | `project_git.ex` | Routed Source Control LiveComponent (`#workbench-git-content`) over node-owned `EvoDash.ProjectGit` (never a direct git call), with `changes`/`commits`/`branches`, `@file_limit` 30, `@branch_limit` 60, and `github_status` as its only GitHub input. |
| `EvoDashWeb.ProjectWindow` | `project_window.ex` | Create/open project window LiveComponent (`#workbench-project-window`): `prepare` (mode `"create"`/`"open"`), `connect_location`/`home`/`up`/`browse`/`browse_path`, `name_project`, `submit`/`open`, async `:browse`/`:project`. |
| `EvoDashWeb.WorkspaceSettingsComponent` | `workspace_settings_component.ex` | Page-owned editor (`#project-settings-editor`) mounted by `ProjectsLive` at `/projects/settings` with an explicit workspace point and node context, not a layout dialog or a `prepare` event. |
| `EvoDashWeb.WorkbenchPreferences` | `workbench_preferences.ex` | Pure `panel/1` for the in-place settings window: locale select (`#workbench-language`, `data-workbench-preference`) + accent select, fed from `Gettext.get_locale(EvoDashWeb.Gettext)`, `Layouts.supported_languages/0` and `SettingCard.accent_palette/0`. |
| `EvoDashWeb.DesktopTitlebar` | `desktop_titlebar.ex` | Desktop-only layer-0 chrome: `titlebar/1` renders `#desktop-titlebar` above `#shell-row` with `data-os`, the shared `<.brand/>`, a `.desktop-titlebar-drag` spacer and `.desktop-titlebar-controls` on every non-macOS OS (`#desktop-titlebar-minimize`/`-maximize`/`-close`, 16px inline SVG, the maximize glyph pair toggled by the hook); `brand/1` is the ONE brand markup. |
| `EvoDashWeb.Layouts` | `layouts.ex` | `workbench_root/1` frames the two sibling LiveView roots, `workbench_chrome/1` renders persistent chrome from `WorkbenchShell` assigns, and `app/1` renders the routed page or a standalone/simple frame (see `layouts/CONTEXT.md`); also exposes `flash_group/1`, `theme_toggle/1`, and `language_selector/1`. |

### Routed Workspace Settings editor

`WorkspaceSettingsComponent` owns the drafts, ordered member roster, and primary checkout configuration rendered by `ProjectComponents.project_settings_body/1` with `target={@myself}`.
The shared body omits `phx-target` when its `target` is nil, but the routed editor always supplies its LiveComponent target.
A change to the assigned node/point scope starts an off-process load when the scope is usable, and generation guards reject obsolete load, save and command replies.
The editor serializes saves with one in-flight `saving` marker.
The local-only `pick_member_directory` event uses the configured `:directory_picker_module` and a supervised off-process worker whose partial update matches the current picker request.
A successful mutation with `notify={:workspace_settings_saved}` sends `{:workspace_settings_saved, node, point}` to the page so it can refresh project navigation.
The details form also edits the workspace SLUG (`slug_input`, seeded from the entry and sent to `WorkspaceEdit.save_details_with_slug/6`); an invalid slug is refused in the component with the localized `ProjectsLive.Workspace.error_message(:invalid_slug)` line and no save is spawned.
A save that MOVED the point (slug changed) clears the drafts, flashes "Workspace slug changed." and sends `{{:workspace_settings_saved, :slug_changed}, node, new_point}` — no reload and no plain notify — because the component never builds router URLs and the host owns the navigation to the new point.
The application's Settings window is a separate shell-owned iframe surface, not this editor.

### Templates, usage, flashes, theme

`Layouts.root/1` embeds `layouts/root.html.heex` for the document, and `Layouts.workbench_chrome/1` embeds `layouts/chrome_frame.html.heex` for the shell markup.
Flash kinds: `:info` → `alert-info` + `hero-information-circle`, `:error` → `alert-error` + `hero-exclamation-circle`, `:warning` → `alert-warning` + `hero-exclamation-triangle`.
Theme is client-side, and `Layouts.app/1` publishes the default accent (blue unless specified) on the routed `#workbench-page`, with the hook synchronizing the effective `data-accent-color` on the page and `#app-layout`.
ProjectsLive's `--project-accent`/`--project-ring-accent` on `#dashboard-root` is separate; shell chrome is token-based (`#app-layout` + sidebar `bg-base-200`, `#main-scroll`/`main#main-content` `bg-base-100`).

## Constraints

- Stateless component modules use `use EvoDashWeb, :html` and do not perform I/O or call LiveView processes directly.
- LiveComponents use `use EvoDashWeb, :live_component` and target their own events.
- Styling is Tailwind CSS + daisyUI — no inline CSS or external stylesheets; icons via `icon/1` (`hero-<name>[-style]`); layout templates live under `layouts/`.
- No component here renders a project's CONTEXT.md, the context tree, or a repository file listing; the only tree/graph renderers are `agents_components.ex` `path_tree/1`, the review changed-files sidebar (`diff_viewer.ex` `file_tree_sidebar/1`, built from a diff) and `commit_graph_view.ex`; "CONTEXT.md" appears only as mode copy in `EvoDashWeb.Helpers` (`mode_label/1`, `mode_description/1`, `detect_mode` hints).
- Shared cross-component utilities come from `EvoDashWeb.Helpers` (status badges, formatting, `blob_preview/2`/`list_preview/2`, `tip/1`).
- **Task cancellation UX (graceful + force kill)** (`task_card_components.ex`): inline Cancel is GRACEFUL (`phx-click="open_cancel_modal"`, no `phx-confirm`) for `[:pending, :running, :awaiting_input]`; the three-dot dropdown adds a `text-error` "Force kill" item (`open_force_kill_modal`) for `[:running, :awaiting_input, :cancelling, :pausing, :paused]` — a freezing or stuck pause must stay killable — under a `gettext("Danger zone")` divider (Delete keeps its `phx-confirm`); `:cancelling` renders IN-PROGRESS (warning pulsing dot + `gettext("Cancelling…")` via `Helpers.task_status_dot_class/1`/`task_status_tint/1`); `layouts.ex` owns NO task-status list and renders no cancel surface.
- **Task pause / resume UX** (same card): Pause (`open_pause_modal`) for `[:running, :pausing]`, disabled — spinner + `gettext("Pausing…")` — while the tree is being frozen or an async call is in flight; Resume (`resume_task`) only for `:paused`, direct for `:clean`, through `phx-confirm` for `:dirty`; the `action_busy` attr (`%{to_string(task_id) => :pause | :resume}`, default `%{}`) disables BOTH and renders the matching spinner label.
  The `:paused` explainer strip is `:dirty` → amber warning (a restart/lease sweep, a quiesce timeout or a forced freeze may have cut off an in-flight tool call) with the snapshot/thaw line (resuming thaws every agent with its saved context; a parent still waiting on its subagents stays waiting) vs `:clean`/nil → neutral `gettext("Paused by you — a snapshot of every agent. Resuming continues from it.")`; `:pausing` joins the amber busy family and pulses, `:paused` gets its OWN `info`/blue family and never pulses. Model and strings → root `./CONTEXT.md` + `docs/task-pause.md`.
- **Task-status atom census** — every dashboard status list is an independent literal and a missing status falls back silently, so a new status must be registered at the sites inventoried in `../evo_dash_web/CONTEXT.md` §"Task-status admission inventory" PLUS, inside this directory, the card's label `cond` + pulse gate (the `true ->` arm prints the RAW atom) and `WorkbenchActiveTasks.live_task?/1` / `pulsing_status?/1` / `active_status_title/1` / `review_tasks/2`; `layouts.ex` owns none.
- Desktop-only surfaces stay inert outside the Tauri shell: directory/file pickers render only when `@tauri_detected and !@remote`, so the headless server shows the manual path inputs.
- **Chrome ownership** — `EvoDashWeb.DesktopTitlebar` owns the shell's layer-0 chrome: `#desktop-titlebar` paints on `--surface-shell` with a `--border-hairline` edge in the in-flow titlebar row, with no z-index or viewport-unit height.
  The strip carries no `data-tauri-drag-region` because the `DesktopTitlebar` JS hook owns pointer dragging and title-bar double-click maximize (Tauri's injected handler would double-fire).
  The shell keeps its native OS decorations until the dashboard asks for frameless chrome via `set_custom_titlebar` `%{active: true}`, which the hook sends only after the strip is live; native chrome returns on `%{active: false}` or any navigation start — so a broken strip leaves the native OS title bar in place instead of an unclosable window.
  Window controls render on every non-macOS OS, including an `unknown` OS (treated as windowed); macOS renders none and its native traffic lights hover over the strip.
  The brand is owned by `DesktopTitlebar.brand/1` and `layouts.ex` never repeats the logo markup; in desktop mode the sidebar's `h-14` brand row is NOT rendered (only the mobile drawer's `#sidebar-mobile-close` header remains) — that absorption is desktop-only, and the strip is desktop-detected (`desktop?`), never breakpoint-gated.
- **`phx-value-*` names must be snake_case** (`phx-value-task_id`, never a kebab suffix like `task-id`): LiveView strips only the `phx-value-` prefix, so a kebab attribute arrives as the hyphenated key `"task-id"` and a snake_case `handle_event` clause raises `FunctionClauseError` on a real browser click (LiveViewTest hides it because a test can pass values explicitly).

## Density & Type Scale (components)

ONE density + type scale: design record `docs/ui-density.md`, tokens `assets/css/density.css`; every component here renders on that ladder and never on an arbitrary font size (`text-[10px]`/`text-[11px]` are banned, 12px is the floor).
Roles: `text-2xs` 12/16 all-caps micro badges/chips/kbd/counts ONLY · `text-xs` 13/18 metadata · `text-sm` 14/20 the UI default · `text-base` 15/24 reading text/task titles · `text-lg` 17/24 card/section titles · `text-xl` 20/26 the one page h1 · `text-2xl` 24/30 hero.
Weights 400/500/600 only; `font-bold` is reserved for numbers, badges and `<strong>`, and bold headings are `font-semibold`.
Controls: `btn`/`input`/`select` 40px, `-sm` 32px, icon-only `btn-sm btn-square`, `btn-xs` only as an inline adornment beside a larger target; the same action weight uses the same size everywhere.
Rows: click targets ≥40px (`min-h-[var(--row-h)]`), dense inspector rows ≥36px (`min-h-[var(--row-h-sm)]`), two-line rows 48–56px (`min-h-[var(--row-h-tall)]`); the fixed 44px commit/gap row and the `.cg-scroll` chain stay CSS/JS-owned.
Cards: body `p-4` (`p-5` single hero card), modals `p-5 sm:p-6`, `rounded-xl` cards/panels, `rounded-lg` controls/chips, `gap-3` inside groups and `space-y-4` between cards.
CSS owns the coarse-pointer ≥44px touch floor and the ≥16px form-value floor (`.workbench-row` is `min-height: var(--row-h)` at `--text-sm`; settings-group, project-picker, Create-menu and git file/branch rows override to `--row-h-sm`); markup never adds `min-h-11`/`pointer: coarse`/`max-sm:` touch variants.
The expanded sidebar is `#sidebar[data-sidebar-collapsed="false"] { width: var(--workbench-left-width, 16rem) }` (256px, NOT the `w-60` utility); below `lg` it is `min(18rem, 86vw)` and the collapsed rail is `w-16`, toggled by the `SidebarCollapse` hook; `.sidebar-label` is a JS marker class with NO CSS rule (the hook adds/removes `hidden`).
The review diff panes stack until **xl** (`flex flex-col xl:flex-row`), the review page's `h1` is `text-xl font-semibold`, and the Settings pane gutters are ONE rhythm: `px-4 sm:px-6` on every pane body, sticky section header, search-results body and save bar.

### `try/rescue` Policy

`try/rescue` is an anti-pattern in these component files; do NOT wrap `String.to_existing_atom/1` in it — normalize untrusted DB data (e.g. archive maps after a Jason round-trip) with a whitelist map lookup (`@known_agent_keys` in `normalize_agent_keys/1`) + `Map.get/3` defaulting to the original key, and any new `try/rescue` MUST carry an inline justification comment.

## Blob & Collection Rendering Caps

No component here may render an unbounded task blob or collection: a task can carry a 100+ MB `result`, and every component re-executes on EVERY render.
Previews come ONLY from `EvoDashWeb.Helpers` (never an ad-hoc `String.slice`): `blob_preview/2` (UTF-8-safe prefix of at most `limit` BYTES, default `16_384`) and `list_preview/2`, both TOTAL and `truncated?`-flagged; a truncation note renders ONLY when `truncated?: true`, and a multi-MB string is previewed BEFORE `EvoDash.MarkdownRender.render/1`.
The ONLY uncapped paths are explicit user actions: `render_result_full/1` / `render_options_full/1` (`truncate: false`), `result_copy_text/1` / `objective_text/1`, and `TaskExportController`.
- `archive_tree/1` renders at most `300` records via `ArchiveHelpers.build_tree_capped/2` (`@max_agent_records`) plus the shared truncation line only when truncated (paging is the real bound: 100 per page); `archive_tree_node/1` caps `result` at `8_192` bytes and `objective` at `4_096` bytes, each with its own byte note, and renders `result` only once `result_loaded?/1`.
- `archive_details/1` renders ONE PAGE from the legacy-named `archive_metadata` attr (no such `%EvoGit.TaskInfo{}` field exists) plus `total` (EFFECTIVE, nil → loaded count)/`dropped`/`exhausted?`/`agent_results`/`loading_more?`/`more_error`/`task_id`/`export_url`: "Load more" (`load_more_task_archive`) only while `not exhausted? and ArchiveHelpers.more_pages?(loaded, dropped, effective_total)` (NEVER `loaded < total`), each agent's `result` on click (`load_task_archive_agent_result`, `phx-value-agent_id`), and the node-aware "Export JSON" link only while `task_id` is present.
- Archive msgids (keep verbatim): "Showing %{shown} of %{total} agent records — export JSON for the full archive" (shared by the task-card tree and the review archive section — one msgid), "%{total} agents — showing %{first}–%{last}", "%{total} agents — showing %{first}–%{last} (earlier entries omitted; export JSON for the full archive)", "%{total} agents", "No more archive entries.", "Load more", "Show result", "Loading result…", "Could not load this agent's result.", "Could not load more archive pages."
  Task-card msgids → `task_card_components/CONTEXT.md`; diff/header msgids → `review_components/CONTEXT.md`; the copy hint is TWO distinct msgids ("… open Full for the complete text" / "… open the Full view for the complete text") — do not merge.

## Design Notes

### Shell motion (disclosures, transitions, palette, flash)

Motion composes the shared `assets/css/motion.css` foundation (`--motion-*` tokens, `motion-fade-*`/`motion-exit-*` keyframes, reduced-motion backstop) — no new durations/easings locally.
- `#workbench-conversations` is the ONLY sidebar `details.motion-disclosure` + `phx-hook="DisclosureMotion"` with a stable id (LiveView refuses a hook without one), a `.workbench-row` summary with a rotating `hero-chevron-right` caret, visible in the collapsed rail; the four destination links above it are plain always-visible rows.
- Dashboard navigation and LiveView patches do not use browser view transitions, node switches do not fade `#main-content`, and `root.html.heex` applies theme changes immediately.
- The project palette fades out through `phx-remove` on `#project-omnibox` — the node `projects_live.ex`'s `:if` actually removes — with `JS.hide(transition: {"motion-exit-fade", "motion-exit-visible", "opacity-0"})`, so backdrop and overlay leave as ONE unit (its overlay-paint rule → `project_components/CONTEXT.md`).
- Flash toasts close symmetrically with the `AutoClearFlash` timer: `phx-click` runs `JS.push("lv:clear-flash") |> JS.remove_class("animate-toast-enter") |> JS.hide(to: "##{@id}", transition: {"motion-exit-fade", "motion-exit-visible", "motion-exit-hidden"})`; the `remove_class` is required because `animate-toast-enter` (`fill: both`) otherwise pins opacity at 1 for good.
- `CoreComponents.show/2`/`hide/2` transition `opacity,transform` — never `transition-all`.

### Shared LLM Selection (`llm_selection_components.ex`)

`EvoDashWeb.LLMSelectionComponents.llm_selection/1` is the pure provider-profile/model/discrete-reasoning picker for Projects, Assistant, onboarding and Settings; attrs are `provider_profiles` (string-keyed maps with `"id"`/`"name"`/`"provider"`), `model_selections` (the ordered atom-keyed `EvoGit.Config.Schema.model_selections/1` projection), `model_spec` (string-keyed `"provider_profile_id"`/`"model"` + optional `"reasoning_effort"`), `id` (default `"llm-selection"`), `provider_event` (`"select_provider_profile"`), `model_event` (`"select_model"`), `reasoning_event` (`"select_reasoning_effort"`), `disabled`, `compact`, `class`, `show_auto_option`.
- Providers emit `provider_profile_id`, models emit `model`, and reasoning stops emit `reasoning_effort` as a ZERO-BASED INDEX into the model's ordered `reasoning_efforts` (never a provider effort string) — call `resolve_reasoning_effort(model_selections, model_spec, value)` from event AND submit handlers (`{:ok, effort_string}` / `{:error, :unsupported_reasoning_effort}`).
- No nested forms, config fetches or credentials — callers own state and resolve the spec; every control is a `type="button"` with `phx-click` + `phx-value-*` (no `form`/`phx-change`), so it works inside `#chat-form` and `<form id="task-form">` without submitting; stale selections carry `aria-invalid`, unavailable persisted providers/models stay visibly unavailable (never substituted), and reasoning stops use only advertised discrete steps, defaulting to the model's supported default (else its first effort), absent for unsupported models and disabled for a single level.
- `TaskFormComponents.task_form/1` takes the same projection/spec + event attrs and renders the picker (`id="task-llm-selection"`) in the toolbar's right cluster; with all new attrs empty, `model_profiles`/`selected_model_id`/`show_auto_model_option` preserve legacy behavior.

### Fused Capsule Controls — class grammar & stable DOM ids

Both capsules share ONE grammar (outer `details.capsule.dropdown.dropdown-top` + `.capsule-panel` + `.capsule-stop`/`.capsule-item` rows) and BOTH roots carry `phx-hook="CapsulePanel"`, which closes on outside click or Escape and keeps the panel open across server re-renders; panels open UPWARD because `.input-card` has `overflow: hidden`.
- Model capsule root: `data-capsule-view="model"` (initial; hook-owned afterwards) + `data-capsule-state`; the mode+speed root has none, and the mode+speed capsule is the only TWO-layer disclosure — Layer 1 `.capsule-stops` quality stops whose entry to Layer 2 is an inner `<details class="capsule-sub">` holding the mode rows as `.capsule-stop` `type="button"` items with `aria-pressed`/`.capsule-stop-active`.
- The model+reasoning capsule is a SINGLE panel with two SIBLING `.capsule-view` containers shown one at a time: model view (`data-view="model"`) = the provider drill row `<button id="<id>-provider" data-capsule-drill="provider">`, then `.capsule-list` (`role="listbox"`, `aria-label` "Model"), then — only when the model advertises efforts — `.capsule-stops` `#<id>-reasoning` (`role="group"`); provider view (`data-view="provider"`) = a `data-capsule-back` row above `#<id>-provider-list`; a provider item emits `phx-value-provider_profile_id` and switches back to the model view WITHOUT closing.
- `provider_trigger_label/1`: blank → "Auto (by rules)" when `show_auto_option` else "Choose a provider profile"; known id → the display name; stale id → "Unavailable profile: %{profile}" with `aria-invalid`; the list's leading item is the blank/Auto row (`phx-value-provider_profile_id=""`), a stale id is a disabled `capsule-item-placeholder`, and each profile is a `.capsule-item` with `.capsule-item-label`/`.capsule-item-active`/`.capsule-item-check`.
- Stable DOM ids: `#task-launch-button`, `#objective-file-button`, `#task-llm-selection`, `#chat-llm-selection`, `#<id>-provider`, `#<id>-provider-list`, `#<id>-model`, `#<id>-reasoning`, `#<id>-reasoning-value`, `#<id>-empty`, `#<id>-model-empty`, `#mode-speed-capsule`, `#quality-level-fast`, `#quality-level-balanced`, `#quality-level-high_quality`, `#mode-option-genesis_existing`, `#mode-option-genesis_new`, `#mode-option-evolve_simple`, `#mode-option-custom_agent`.
- `mode_description/1` is a LONG sentence rendered ONLY as the trigger's `title`; `.capsule-main`/`.capsule-subrow` show the SHORT `mode_label/1` ("New project" / "Init existing" / "Evolve" / "Custom"; subrow "Mode · <short label>").
- `<form id="task-form">` carries a hidden `<input type="hidden" name="mode" value={@mode}>` — the ONLY form field for the combined UI mode string (Layer-2 mode buttons are `type="button"`); without it `ProjectsLive.handle_event("task_submit", %{"prompt" => _, "mode" => _})` raises FunctionClauseError.

## Known Issues

### Duration formatting

- `Helpers.format_duration/1` is the ONE millisecond duration formatter (`"#{Float.round(ms / 1000, 1)}s"` for an integer — `0` → `"0.0s"` — and `""` otherwise), imported through `use EvoDashWeb, :html`; `WorkbenchActiveTasks.format_elapsed/1` is a different unit (elapsed SECONDS), not a duplicate.

### Project shortcut identity

- `WorkbenchProjects` matches current rows by node and workspace point (`data-workbench-project`/`-project-point`), not by a member's checkout path.
- The sidebar header reads `gettext("Recent workspaces")` (its section `aria-label` matches): the rows are workspaces, so the copy names the workspace, never the repository.

### `phx-click` + JS hook on the same element — double firing

`phx-click` + a `phx-hook` on the SAME element sends BOTH the hook's handling AND the `phx-click` event; don't put both on one element unless a matching `handle_event/3` clause exists.
The directory-picker "Browse" buttons (`project-path-browse-button`, `new-project-location-browse-button`) carry ONLY `phx-hook="DirectoryPicker"`, which pushes `"directory_pick"`; adding `phx-click` there has no clause → `FunctionClauseError` → LiveView crash (pinned by `project_components_test.exs`) — detail → `project_components/CONTEXT.md`.

### Component tests pin the shell/page ownership split

`layouts_test.exs` checks the detached roots and the shell's workspace-point shortcuts, including the routed settings links and per-section context menu.
`project_git_test.exs` pins that only the supplied upstream status enables the push-only Issues footer outside the scroller.
Mounted-route tests join the page and shell, bind the shell using the page's scope token, and exercise Issue events against the routed owner.


## Review-entry matrix — which statuses route to `/review/<id>`

ONE rule across the dashboard: every FINISHED task is reviewable and `/review/<id>` renders whatever happened honestly, while repo-less `:reflect` tasks are the only exclusion because they have no code.
| Entry point | Predicate | Statuses routed |
|---|---|---|
| Task card Review button (`TaskCardComponents.show_review_button?/1`, private) | finished-status allowlist + `Map.get(task, :type) != :reflect` | `:completed`, `:cancelled`, `:failed` |
| Sidebar review route / triage (`LiveHooks.NodeAware.show_review_button?/1`, public) | same finished-status allowlist + `:reflect` exclusion | `:completed`, `:cancelled`, `:failed` |
| Workbench history panel (`workbench_component.ex`) | every finished task | `:completed`, `:failed`, `:cancelled` |
| Sidebar "Needs review" BUCKET (`NodeAware.partition_active_tasks/1` → `WorkbenchActiveTasks.review_tasks/2`) | `:completed` + nil `review_status` + `show_review_button?/1` (the store's composite `needs_review` predicate) | `:completed` ONLY |
| Tasks page `needs_review` status filter (`TasksLive.PageLoad`) | the same store composite predicate | `:completed` ONLY |
**Route ≠ triage slot.** A `:failed` (or `:cancelled`) task gets a review LINK so its branch, diff and failure report stay reachable, but never a "Needs review" slot; the section's "View all" therefore targets `/tasks?status=needs_review` (`/tasks?node=<id>&status=needs_review` on a remote view) rather than the unfiltered list.
Candidacy stays RESULT-AGNOSTIC (no `branch_name`/`no_changes` check) — a multi-repo task may have changed only a NON-primary member, and a failed run's branch is exactly what a reviewer needs.

## Workspace presentation

A project IS a workspace (`docs/workspace-model.md`), so presentation states what a run actually owns: the card shows the display name + a member-count badge and one labelled `VCT point` line, the expanded card shows the ordered member roster and the workspace-context commit, Review renders ONE repo card per member, and the routed Workspace Settings page edits the name/description and the ordered member list.
Every such component is presentational and TOTAL over nil/blank facts (`EvoDashWeb.WorkspaceFacts` is the ONE reader), so a legacy task and a half-populated workspace both render safely.
Wording is `gettext`-wrapped with a zh_CN anchor comment wherever a meaning needs pinning (workspace, member, primary, VCT point).

## Task Cards & the Summary-Map Contract

`Layouts.workbench_chrome/1`'s Active Tasks sections and the Tasks page are fed by summary maps from `EvoGit.TaskRegistry.list_tasks_summary/1` (`layouts.ex` declares no `@tasks` attr; the dashboard renders no main task list); interactive sessions (`session_mode == "interactive"`, read as `Map.get(task, :session_mode, "oneshot")`) appear in NEITHER sidebar task section — the always-present Conversations block is their one list.
`task_card/1` never fetches anything itself: the owning LiveView loads the heavy payload per expanded card into a separate `detail` (and its `archive` envelope) and owns the `retry_task_detail` / `load_task_archive` / `load_more_task_archive` / `load_task_archive_agent_result` events; Review is the only page that still loads full `%TaskInfo{}` structs.
Card chrome is the CSS-owned surface system (`assets/css/surfaces.css`): the wrapper is `task-card` + `data-variant` (default `flat` = a LIST ROW — canvas fill, hairline border, no shadow, no accent bar; `raised` is the opt-in card treatment) + `data-selected={@focused}`, the accent bar is `task-card-accent`, the live status badge is `task-card-status`, and every nested detail/options panel is `task-card-panel`; markup carries NO shadow/depth utility, and the status tint `task_card_tint/1` writes a semantic FILL + border wash only.
The 19-key summary map, the `detail`/`archive` envelope, field-access rules, detail/error/archive states, per-member `repos` rendering, Review-button candidacy and the field-usage audit → `task_card_components/CONTEXT.md`; the summary-map field list itself → `../evo_dash_web/CONTEXT.md`.

## Archive result presentation invariants

`archive_components.ex` and `review_components.ex` own distinct private lazy-result reducers, not one shared state machine: `ArchiveComponents.cached_result_view/2` treats an `:ok` cache without a map entry as `{:error, :not_found}`, while `ReviewComponents.result_view/2` treats an `:ok` cache without an entry as a loaded empty value; both prioritize a result key already present on the record (including nil/empty), and neither fetches on render — do not unify them without deciding and testing the missing-entry difference.

## Token & Cost Usage Display Sites (targets for any cost caveat/notice)

Token counts are provider-reported but cost is BEST-EFFORT (peak-hour pricing, stale tables); there is NO shared stat-block component — only the formatters are, and `EvoDashWeb.Helpers.cost_estimate_notice/1` renders the shared muted `<p>` at ALL 5 sites, right after their cost rows: `TaskCardComponents.task_card/1` (TasksLive expanded card), `ArchiveComponents.archive_tree_node/1` (4 tiles), `ReviewComponents.Header.task_summary/1`, `ReviewComponents.archive_tree_node/1`, and the AgentsLive usage panel (`phx-click="toggle_usage"`, no Cache Creation tile).
Labels ("Token & Cost Usage" #1/#3, "Token and Cost" #5, "Input/Output/Total Tokens", "Cached Tokens", "Cache Creation" #1/#3 only, "Cache Hit Rate", "Input/Output/Total Cost", plain "Cost" #2/#4) and the formatters `Helpers.format_number/1`, `format_cost/1`, `format_cache_hit_rate/1` are the only shared pieces — every stat block is re-implemented inline; only `TaskExportController` also reads `usage`.
`EvoDashWeb.Helpers.tip/1` is the canonical inline info icon (`tooltip` span + `data-tip` + `hero-information-circle`); a plain `title=` is the lighter convention, the `LegendTooltip` hook exists only for tips an overflow container would CLIP, and labels are `gettext/1` on the DEFAULT domain (the only `dgettext` is `core_components.ex`, domain "errors").
Test pins: `helpers_test.exs`; `archive_tree_test.exs` (the ONLY render-level usage-tile assertions, plus the `build_tree_capped/2` and paging-helper pins); `agents_live_test.exs` clicks `button[phx-click='toggle_usage']`; sites #1 and #3 have NO direct assertions.

## Design Conventions — Adwaita token grammar (markup)

Repo-wide Adwaita token grammar (alpha floor, hairlines on flat `bg-base-100`, corner radii, `*-content` only on solid fills, no raw color literals, exactly ONE dim layer for empty/loading states) lives in the parent `lib/evo_dash_web/CONTEXT.md` → "Design Conventions"; apply it to NEW markup here, but never restyle helper OUTPUTS.
- **Locked contracts**: the `EvoDashWeb.Helpers.task_status_*` / `agent_status_*` / `connection_status_*` class helpers, the task-form bottom-toolbar DOM order + `data-layout`, the `phx-hook`/`phx-click` bindings, and the chart CSS-var strings; markup class LITERALS may be polished, but helper outputs are the single source of truth.

## Motion, loading skeletons & shared usage formatting

- Loading placeholders come from ONE component — `EvoDashWeb.Components.Skeleton.row/1` (`skeleton.ex`: `:count`, `:class`, `:bar_class`, decorative `aria-hidden` bars over the `.skeleton` shimmer); every site reserves the incoming block's height through `:class` and keeps its own caption as the live status line.
- Cache-hit BAR values come from `EvoDashWeb.Components.UsageFormat.cache_hit_percent/1` (`usage_format.ex`), the ONE `min(round(cached / input * 100), 100)` derivation; `Helpers.format_cache_hit_rate/1` owns the adjacent text, and ms duration text stays in `live/home_live/assistant_message.ex`.
- Component motion uses the shared vocabulary only: `animate-detail-enter` (card detail body, mounted archive section), `motion-panel motion-panel-slide motion-panel-open` (appended archive nodes, a loaded archive result, the staged-attachment chip row), `motion-panel motion-panel-open` (opacity only — the `<tr>` process detail row), `motion-disclosure` + `phx-hook="DisclosureMotion"` (the card's Execution Logs disclosure and every Settings `<details>`), `wizard-step-enter` (Settings provider detail + wizard panels), and a rotating `hero-chevron-right` as the process row's affordance.
- **Exit ownership** — a `phx-remove` belongs on the node a patch actually discards, and only that node runs it (`:if` node, `:for` row, `case`-branch swap, or the one wrapper a page gates behind `:if`); nodes owning exit in BOTH directions: `#staged-attachments`, `#process-details-<id>`, the archive per-agent card, the archive `{:loaded, preview}` block, `#approval-dialog`, and in `composer.ex` `#chat-queued-echoes` plus the upload chips.
- `JS.remove_class` of the entrance class is mandatory wherever the entrance used `motion-panel-open` / `motion-panel-slide`: they use `fill: both`, so the retained animation value would outrank the exit classes and only the removal delay would remain.
- Deliberately one-way (enter-only) motion: `animate-detail-enter`, `wizard-step-enter`, `motion-list-enter`/`ListEnter`, `skeleton`, `animate-pulse`/`animate-ping`.
- `/tasks` and `/processes` rows are KEYED LiveView streams (`#tasks-stream`, `#processes-rows` via `stream/3` + `stream_insert/3`/`stream_delete/3`) inside a `ListEnter` scope wrapper (`phx-hook="ListEnter"` + `data-list-enter-scope` and a per-row `data-list-enter-key`; hook at `assets/js/hooks/list_enter.js`); `ProcessComponents.execution_row/1`'s `entering` flag adds `process-row-enter` instead.
- `task_card_components/result_render.ex`'s `render_result_full/1` and `options.ex`'s `render_options_full/1` are VALUE helpers (their parameter is misleadingly named `assigns`), not function components, so they deliberately carry no `attr` declarations; making them real components would change both call sites in `live/tasks_live.ex`.

<!-- genesis:local -->

### Restrained shell and core controls

`Layouts.app/1` keeps a semibold base-size wordmark and flat tinted active navigation (no selection shadow).
The Assistant link uses `/assistant` (label `gettext("Assistant")`, `hero-chat-bubble-left-right`), sits right after Active Tasks, keys to `current_page == :assistant` and threads the node through `with_node_param/2`; the sidebar always renders a `Conversations` section (body `HomeLive.SessionList.session_list(assigns)`, rows `#chat-session-<id>`, load owned and stale-guarded by `LiveHooks.NodeAware`).
The chat approval surface belongs to `live/home_live/approval_dialog.ex` (`#approval-status-bar` + one `<dialog id="approval-dialog" class="modal" phx-hook="DialogModal">` with 1-of-N stepping, Deny / Allow once, sudo warning); the guide panel renders only when `@guide` exists ("Genesis Guide", Dismiss when `dismissible`, node-aware "Go" link).
Below `lg` main content uses `pt-16` (desktop `lg:pt-4`); the fixed configuration notice lists its lines through `EvoDashWeb.ConfigIssues.lines/1` and never blames the LLM model.

### Task Form — Single-Card Two-Layout Design (`task_form_components.ex`)

ONE card (`.input-card`) holds the objective textarea AND the bottom toolbar (`.input-controls`) last, in normal flow (never `position: fixed`).
`layout_for/1` (public, unit-tested) seeds `data-layout` on `.input-layout`: `@short_objective_threshold 1200` → `:expanded` above 1200 graphemes OR 32 explicit lines, else `:compact` (also non-binary); compact auto-grows to ~16 lines, expanded fills the card (internal scroll, no max-height).
There is NO per-keystroke server event: the `AdaptiveInput` hook mirrors the thresholds, flips `data-layout` while typing, autogrows and re-asserts it via a MutationObserver on `.input-layout`; `task_placeholder/2` computes the placeholder ONCE per render (`""` while `@disabled`) on two channels — `placeholder` (SSR) and `data-placeholder`.
- **Bottom toolbar — same DOM order in both layouts**: attach-kind dropdown → `#mode-speed-capsule` (LEFT), then the right cluster custom-agent select → model capsule → `button#task-launch-button` (LAST, no auto margin); the cluster's FIRST element carries `ml-auto`.
- `@use_llm_selection?` is true when `provider_profiles`/`model_selections` is non-empty or `model_spec` is neither nil nor `%{}`: `#task-llm-selection` then renders before the send button and the legacy `select_model` dropdown is suppressed; otherwise the legacy select renders (`name="model_id"`, options = configured `profile.id`, blank `Auto (by rules)` when `show_auto_model_option` or `selected_model_id` is nil/blank, gone when `model_profiles` is empty).
- `#mode-speed-capsule` carries `phx-value-mode` + `phx-value-level` + `phx-hook="CapsulePanel"`; speed/quality is a task-level policy with no input name, so the owning LiveView threads its state. A workspace selection keeps every mode option enabled and renders ONLY the read-only roster `#task-form-workspace-members` from `workspace_entry`.
- **Attach-kind dropdown (FIRST)**: `<details class="dropdown dropdown-top" phx-hook="FilePicker" id="objective-file-attach">` whose `<summary id="objective-file-button">` is the "+" trigger; exactly three `type="button"` items with NO `phx-click` — `text`/`objective_file`, `image`/`objective_file_image`, `audio`/`objective_file_audio` — delegated over `[data-picker-kind]` to push `"file_pick"`; `#objective-file-manual` is a DIRECT sibling after the `<details>` (found via `closest(".input-controls")`), and `"file_pick_manual"` shares `ProjectsLive.AttachFile`.
- **Staged media attachments**: `attr(:staged_attachments, :list, default: [])` holds string-keyed `%{"type" => "image"|"audio", "name" => basename, "media_type" => IANA, "data" => raw binary}` read via `attachment_attr/2`; the chip row `id="staged-attachments"` renders `staged_kind_label/1` + basename + remove (`phx-click="remove_staged_attachment"`, `phx-value-index`) and NEVER the `"data"` binary.
- **Circular send button**: `button#task-launch-button` (`type="submit"`, `aria-label`/`title` = `gettext("Launch")`, `data-mode={@mode}` + `data-resume`).
- **CSS**: `.input-layout`/`.input-card`/`.input-prompt`/`.input-controls` are load-bearing (hook `closest/1` + selectors); the declarations and the mobile `--app-vh` rules → `../CONTEXT.md` §Task Form.
- **Composer wrapper**: `.workbench-composer[data-composer-kind="task"]` owns the flex column around `form#task-form` and its sibling inline options; `.workbench-composer-editor` wraps `textarea#prompt.input-prompt`, and `.input-controls` IS `.workbench-composer-toolbar`, so Attach first / Launch last survives.
- **Form field ownership**: `form#task-form` contains the objective (`textarea name="prompt"`), hidden `mode`, agent selection, model/reasoning picker and attach controls; there is NO project/repo path input, because the selected workspace is page-owned.
- **Inline options**: `TaskOptionsComponents.options/1` owns `section#task-options.workbench-task-options` and its labelling heading `h2#task-options-title`, with Build System for Genesis and Archive agent detail / Persist agent state for every mode, without a Configure gate; these apply to the current run, while Workspace Settings manages shared configuration and repositories. Both toggle labels come from ONE shell — `option_toggle_class/0` → `.workbench-task-option-toggle flex min-h-[var(--row-h-tall)] cursor-pointer items-center gap-3 py-1`.
- `task_form/1` renders the section by default when enabled; a page that places it separately sets `show_options={false}` and calls `task_options_tab/1` once without a second heading or section wrapper.
- **Advanced options**: `details#task-advanced-options` (`DisclosureMotion`) holds Starting Node, Starting Commit and Resume from in Evolve and Custom Agent mode; it seeds `open` from prefilled values and leaves subsequent toggling to the browser. The visible `#task-node-path-help` is associated with `#task-node-path` by `aria-describedby`.
- Option inputs are associated with the sibling form via `form="task-form"`; the exception is `#persist-agent-state-toggle` (default CHECKED), which has no `name`/`form=` and uses `phx-click="toggle_persist_agent_state"` to update the `:persist_agent_state?` assign read by `ProjectsLive.LaunchOptions`.
- **Tests** (`task_form_components_test.exs`) pin the toolbar contract (attach dropdown first with its three `[data-picker-kind]` items, capsule ids/`phx-value-*`/active class, model capsule in the right cluster, `#task-launch-button` LAST, `disabled={@disabled}`, mode-option values/order), `layout_for/1` boundaries and the disabled welcome overlay.

### Shell, sidebar and scroll topology

The sidebar (`layouts/chrome_frame.html.heex`) is a `z-50` stacking context above `#main-scroll` (`z-0`), so its dropdowns paint above the content and must never be clipped: `SidebarCollapse` adds `overflow-visible` in BOTH branches and `<aside id="sidebar">` carries `overflow-visible!`.
The sidebar overlay is `z-40` and the hamburger is `z-50`, while page feedback and top-layer dialogs stack independently of the page scroller.
The bottom bar owns application Settings (`#workbench-settings`) and sidebar collapse, while simple navigation has no Workbench sidebar or top bar.
The routed `#workbench-page` owns `#main-scroll` (`flex-1 overflow-auto`, `bg-base-100`) and the `#desktop-quit-hook`/`main#main-content` chain inside it, so a scroller's own background stays visible at every scroll offset.
`main#main-content` (`flex-1 min-h-0`) keeps a redundant same-color `bg-base-100` and MUST keep `min-h-0` — main being viewport-capped is what makes Projects' expanded task-form pin-to-bottom and Home's internal chat scroll work.
**In-shell page height contract** — a page sizes against `main#main-content` (already viewport minus the persistent top bar), never against the viewport; `.shell-fill` is the ONE utility for a page root that must FILL it, `--shell-topbar-h` is the only chrome-aware height/cap source, and no in-shell page takes `height`/`min-height` from `100vh`/`100dvh` (a `max-height` CAP may) — chain detail → `layouts/CONTEXT.md`.

## Render Cost Map — per card / per pane

Every component here re-executes on EVERY LiveView render (nothing memoizes), so the sites below repeat work per render — all bounded by the caps above; `result` and loaded archive entries arrive decoded from the Store Codec, so no `Jason.decode`/base64/regex-over-a-huge-string work lives here.
- Cost/token/cache formatting, `render_options`, `render_result`, `result_copy_text`, `cost_estimate_notice`, logs and archive sit INSIDE `if @show_details` gated on `detail.state == :ok`, so a collapsed card and a loading/errored detail render in O(1); `task_card/1` hoists every derived value into its body (status badge/dot/label, accent + tints, review trio, `model_label`, `busy_action`, objective/title/collapsed repos, each clock-reading `relative_time` at most once per timestamp) so the HEEx only interpolates; `/tasks` and `/processes` render KEYED streams, so a list change re-renders one row.
- Diff pane re-parses per render (`parse_diff_lines_bounded/1` ≤2000 lines, `build_diff_segments/1`, `build_split_pairs/1`); `file_tree_sidebar/1` rebuilds + sorts the tree, aggregates per-directory stats and downcases every path; `split_diff_layout/1` sums the file stats in ONE pass.
- Commit-graph cost (per-render `Geometry.positions`/`geom`/`lane_chips`, per-edge `Geometry.edge_geo/3` scans bounded by the 100-commit cap) → `agents_components/CONTEXT.md`.

## Workbench chrome (sidebar sections, recent workspaces, top bar, GitHub, tab rail)

Model, JS behaviour and CSS half of the shell chrome → `../CONTEXT.md` (§Workbench chrome & draft scope), `../../../assets/CONTEXT.md`, `../../../assets/css/CONTEXT.md`; the markup below is what those contracts are pinned to.
- **Sidebar sections**: `#workbench-settings` is the settings-window slot in the bottom bar, and the sidebar carries TWO disjoint task sections, both top-level (never inside a disclosure) and both rendered only while their bucket is non-empty: `#workbench-active-tasks` = LIVE tasks only (never finished ones, never sessions) with `.workbench-task-group-header` per-project labels (muted `text-xs` uppercase micro-type with real padding below, so a label never borders the first task row), and `#workbench-needs-review` = the review candidates as its own compact section (heading + `#workbench-needs-review-count` + at most five newest rows + "View all"), which must never look like part of Active Tasks.
  `row/3` is the ONE row view model (`key`/`label`/`sub_line`/`href`/`dot_class`/`pulse?`/`title`/`status_title`); rows keep `data-sidebar-task-link` + `.sidebar-label` + `data-list-enter-key`, and the ListEnter hook mounts on the rows WRAPPER `#workbench-active-tasks-rows` (`.space-y-1`, `data-list-enter-scope` = `"sidebar|" <> (node_id || "local")`), never a row; the key is the TASK ID (`task_key/1`), so a status change cannot replay the entrance.
  Active Tasks links `pending | running | finalizing | cancelling | pausing` to `/agents?task=<id>` and `paused` to `/tasks?task=<id>` for Resume; history links live tasks to `/tasks?task=<id>` regardless of status, finished/reviewable tasks open `/review/<id>` and conversations `/assistant?session=<id>`, with the viewed node riding along as `node=`.
  `review_more_href/1` builds `/tasks?status=needs_review` (`/tasks?node=<id>&status=needs_review` on a remote view, node param FIRST by hand: `Helpers.with_node_param/2` joins with `?` and would corrupt a parameterised URL).
- **Recent workspaces** (`WorkbenchComponent` `mode: :projects`, rendered by `WorkbenchProjects.projects_section/1`) lists workspace shortcuts only in the sidebar, up to `@recent_project_limit` (5) newest across hosts plus the forced current row matched or synthesized by node and project point (`is-current`, `aria-current="page"`, `phx-mounted={JS.ignore_attributes(["class", "aria-current"])}`).
  The section preserves `#workbench-recent-projects`, `#workbench-open-directory`, `#workbench-new-project` with `data-workbench-attention`, `data-workbench-projects-loading`, and the per-row `data-workbench-project-row` empty-state probe.
  The sidebar may seed its roster from the `:project_registry` transport cache, but that roster is not a source of GitHub status or checkout detection.
  Each `.workbench-project-heading` pairs the overview link with a keyboard-focusable `a.workbench-project-edit` for a workspace point (CSS may hide it visually, never with `display: none`), and `#workbench-project-settings` is present when the current project is a workspace point.
  Both settings links carry the workspace `project` and optional `node` in `/projects/settings` and use LiveView patch from a Projects action or navigate from another page.
  The section renders one hidden `#workbench-project-menu` (`role="menu"`) after `.workbench-project-list` regardless of row count; the JS hook copies the chosen row edit link's `href`, `data-phx-link` and `data-phx-link-state` to the menu's `data-workbench-project-menu-action="settings"` anchor.
  The row's ordinary `/projects` overview href and `data-workbench-project` use the same workspace point, and only the deliberate last-tab close uses `wb_home=1` to suppress auto-open.
  `.workbench-project-name` stays a title at `var(--text-sm)` weight 500/600 with full-strength ink, never smaller than a task label.
- **Top bar**: `Layouts.workbench_chrome/1` renders `header.workbench-top` with `WorkbenchTabRail` plus the scoped Git and History toggles, without recents, a top-bar LiveComponent, or an Issues control.
- **GitHub ownership**: the routed `WorkbenchGitHubOwner` adapter requires a confirmed Git checkout from the page and never seeds detection from a remembered workspace selection.
  While a task lookup is pending with no checkout, the adapter may reserve the last confirmed scope on the same node with no conflicting explicit selection, but suppresses Git actions and Issues until the lookup settles.
  Reserved state is reused only once the page confirms the same node, selection and checkout.
  For a workspace, the guarded asynchronous read checks that the page checkout belongs to that workspace before selecting its primary member's OS path for `gh` detection.
  Registry refreshes revalidate the primary path without restarting upstream detection when it is unchanged.
  `WorkbenchGitHub` is the single upstream, issue-list, modal and fix owner, and scopes async replies to their request and checkout rather than publishing or seeding a transport GitHub status cache.
  It renders `ProjectGit` through `#workbench-git-portal` into the persistent shell's `#workbench-git` aside without transferring LiveView or event ownership.
  `ProjectGit` renders only the supplied `github_status` for Issues, clearing it on an explicit `nil` or a scope change without status while deriving scope from merged assigns for partial updates.
  The footer is the only Issues entry point and pushes `open_github_issues` through the `WorkbenchGitHub` hook to `#workbench-github-owner` without a `phx-click` handler of its own.
  Every eventful element in `GitHubComponents.issues_modal/1` uses `phx-target={@target}`, supplied as `@myself` by the owner.
  A refused fix displays the exact `ProjectsLive.FixIssue.start/3` error in `#github-fix-error` (`role="alert"`), and a markdown-fetch failure uses `GitHubComponents.error_message/1` there.
  The owner clears that error on close, reopen, re-fetch or the next fix, and a successful fix flashes and navigates after the shared `:evolve` start path.
- `Layouts.workbench_chrome/1` accepts `workbench_new_conversation?` (default `true`) through the projected route scope; `false` omits only the scoped New conversation button in the Create rail menu.
- **Tab rail** (`EvoDashWeb.WorkbenchTabRail`): `#workbench-tabs` (`role="navigation"`, `aria-label` states the Alt+Left / Alt+Right cycle contract) renders server-EMPTY with `phx-update="ignore"` and is filled entirely by the `Workbench` hook; the published DOM is `div.workbench-tab[data-tab-key]` (`.is-current` when active, `[data-preview="true"]` for a not-yet-open preview) > `a.workbench-tab-link` (`aria-current="page"`) + `button.workbench-tab-close[data-workbench-close-tab]`.
  The server-owned, noninteractive `.workbench-context-title` is the first direct child, immediately before `#workbench-tabs`, and exposes the full label as its text and `title` without becoming a tab; it resolves a scoped display name (`workbench_context_name`), then the supplied project path's basename, otherwise a Gettext route label.
  `#workbench-create` and `#workbench-tabs-overflow` are the rail's two `<details>` menus after the tab list; the latter starts `hidden`, uses `phx-update="ignore"` to retain the native `open` state and hook-populated `#workbench-tabs-overflow-list`, and is revealed only on overflow.
  The static `#app-layout` dataset provides localized labels (`data-workbench-new-task`, `-new-chat`, `-close`, `-keep-open`, `-next-tab`, `-prev-tab`, `-chats`), while `#workbench-page` supplies the route, title, node, project, task, session and draft identity.
  The page publishes the same `data-workbench-task` ID for `/tasks?task=<id>` and `/review/<id>`, leaves `data-workbench-node` blank for local, and emits `data-workbench-default-draft` only for an overview-provided Assistant URL.
  The browser bridge observes the committed page marker in `#workbench-page-host`, sends its `data-workbench-shell-scope` token as `workbench_scope`, and consumes page metadata without treating chrome as the route source.
  History links expose `data-workbench-item="task"`, `data-item-id` and `data-item-href`.
- **Right panels closed by default**: `#workbench-history` and the Git portal target `#workbench-git` render in the initial chrome with `hidden` and `data-panel-state="closed"` at every breakpoint.
  The `Workbench` hook owns panel state, toggle `aria-expanded`, overlay/resizer behavior and `inert` on the routed scroller, and the Git aside remains mounted even when no Git pane is available.
  Panel scroll topology (one scrolling list per panel) and the `#workbench-git-diff-host` portal are documented in `../../../assets/css/CONTEXT.md`.
  While the page resolves its scope, `workbench_history_scope_pending?` publishes `data-workbench-history-scope-pending="true"` and projects pending state through the scope token so the shell keeps the History toggle and aside mounted without reading filters or rows.
- **History search form**: one `<form id="workbench-history-filters" phx-change="history_filters" phx-submit="history_filters" phx-target={@myself}>` places `.workbench-history-filters` first with `#workbench-history-project-filter` (`name="project"`, leading empty "All workspaces") and `#workbench-history-status-filter` (`name="status"`, leading empty "Any status"), then `#workbench-history-query` wrapping `#workbench-history-search` (`name="query"`, `phx-debounce="300"`), then the `.workbench-history-switch` group with `data-history-kind="tasks"|"conversations"` and two `type="button"` controls (`data-workbench-kind="task"|"chat"`, server-rendered `aria-pressed`, `phx-click="history_kind"` + `phx-value-kind`); the selected Workspace filter conveys the scope without a separate heading, `.workbench-history-row` shows a one-line truncated `.workbench-history-title` over `.workbench-history-meta` (only conversation rows carry a `.workbench-history-kind` icon), and `[data-workbench-more]` (`phx-click="more_history"`) pages.
  Tasks come from `NodeContext.list_tasks_page/2` (`:search`/`:project_path`/`:status`, page size 15), conversations filter `HomeLive.SessionList.load/1` rows, and every read is OFF-process (`start_async` + `EvoDash.SafeCall.run/1`) behind `history_sig` AND the request signature; `data-workbench-history-empty="true"` marks ready-and-empty.
  A task row's destination follows its LIFECYCLE state (`task_row/3` → `task_row_href/3`, split by `@finished_task_statuses`): FINISHED opens `navigation_path("/review/#{id}", node_id)`, LIVE opens `navigation_path("/tasks", node_id, task: id)`, a chat row stays `/assistant?session=<id>`, and `active` only sets the presentational `data-item-active`; filter state is never persisted, so a remount restores only the PROJECT (URL `?project=`) and the panel open flag (`sessionStorage` `genesis-workbench.history` / `genesis-workbench.git`).
