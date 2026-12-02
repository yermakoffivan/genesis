# Project Components (palette, Workspace Settings body, workspace readers)

## Intent

The Projects page's picker and settings surfaces: ONE command palette over the workspace roster, the Workspace Settings body that edits one workspace, and the pure readers that make a flat workspace entry safe to render.
Every module here is presentational — the hosting LiveView (or `EvoDashWeb.WorkspaceSettingsComponent`, which reuses the same body markup) owns the state, the mode assign and every `handle_event/3` these components fire.

## Routing Table

This directory has no child subdirectories: `palette.ex` (`EvoDashWeb.ProjectComponents.Palette`), `project_settings.ex` (`…ProjectSettings`) and `workspace.ex` (`…Workspace`).

## API Surface

### `project_components.ex` — the façade

`project_omnibox/1` renders the trigger, the `#project-omnibox` wrapper and, while `@palette_open`, the `.project-palette-backdrop` (`phx-click="close_project_palette"`) plus `#project-palette` (`.project-palette-overlay`, `phx-keydown="palette_keydown"`, `phx-click-away="close_project_palette"`) around a re-keyed `#palette-body-<mode>` column that replays the entrance animation on a mode switch.
Public re-exports: `filter_projects/2`, `project_settings_body/1`.

### `Palette` — search, rows, actions

- `filter_projects(entries, search)`: trims and downcases the query, a blank query returns the roster unchanged, and every other query keeps the entries whose haystack contains it — display name, slug, point, description and every member's name/path; a non-list roster reads as `[]` and a non-map entry never matches.
- Rows are keyed by the workspace point: `phx-click="open_workspace"` + `phx-value-point` + `data-workbench-project-point` (the tooltip), showing the display name with the primary member's OS path secondary.
- "Forget workspace" is a SIBLING button of the row (never nested, `phx-stop-propagation`, `phx-value-point`, `aria-label={gettext("Forget %{name}", …)}`, hover-revealed) so it cannot trigger the row's `open_workspace`; it renders on local AND remote rows.
- Order after the rows: "Open by Path" (`project-path-input`, `PathAutocomplete`) then "Create New Project", which is hidden when `@remote`; an empty result renders the "No matching workspaces" line.
- The search input (`#palette-search-input`) carries `phx-keydown="palette_keydown"` + `phx-change="palette_search"`; the `:open_path` input carries its own keydown and `phx-key="Escape"`.
- The two native Browse buttons (`project-path-browse-button`, `new-project-location-browse-button`) render only when `@tauri_detected and !@remote` and carry ONLY `phx-hook="DirectoryPicker"` — the hook pushes `"directory_pick"` and `ProjectsLive` runs `EvoDash.DirectoryPicker`; adding `phx-click` there has no matching clause and crashes the LiveView; under `?node=` the manual path inputs are the fallback.
- `create_project` (the create form) is local-only.

### `ProjectSettings` — the workspace editor

- `body/1` (`project_settings_body/1` through the façade) renders one stack of always-expanded, labelled page panels with no modal, disclosure, or page heading of its own.
- `#project-workspace-details`: `phx-change="workspace_details_input"` + `phx-submit="save_workspace_details"` over the editable display name, the editable slug (`#workspace-slug-input`, `name="slug"`, seeded from `workspace_slug_input` and falling back to the entry's own slug, disabled while the workspace is missing or a save is in flight) and the description; the slug composes the read-only `vct:///workspaces/<slug>` point rendered beside them.
- `#project-workspace-members`: the ORDERED member list (first = primary) with `move_workspace_member` (up/down) and `remove_workspace_member` (`phx-value-member-id`) controls, plus an add form (`workspace_member_input` + `phx-submit="add_workspace_member"`) whose value is a repository path or member point.
- `body/1`'s optional `target` attr is the event-routing seam: nil renders NO `phx-target` at all, so every event stays page-owned (`ProjectsLive`), while a `%Phoenix.LiveComponent.CID{}` (`@myself`) stamps `phx-target` on `#workspace-details-form`, `#workspace-member-add`, `#workspace-member-browse`, both `move_workspace_member` buttons, the `remove_workspace_member` button and the dev-command `run_command` buttons, routing them to that LiveComponent.
- `#workspace-member-browse` renders only for local workspaces and uses `phx-click="pick_member_directory"` with `phx-target={@target}` so `WorkspaceSettingsComponent` owns the picker and fills `#workspace-member-input` without submitting the form.
- The Browse button retains `data-picker-id="workspace_member"` and `phx-value-picker-id="workspace_member"`, but must not use the palette's `DirectoryPicker` hook because that would also push `directory_pick` to the parent LiveView.
- An unloaded roster renders the disabled "Loading workspace…" state instead of raising; every attribute carries a safe default.
- The point renders read-only in the `[data-workspace-point]` row of `#project-workspace-details`, under a note that changing the slug updates the point and the tasks linked to it; there is no separate read-only identity row, and the slug is edited only through that input (never a second point field).
- `#project-primary-repo-config` shows `genesis.toml` status, the project root and the optional worktree init script for the PRIMARY repository.
- `#project-dev-commands` appears only when commands are configured for the PRIMARY repository and lists them in sorted order (`run_command` + `phx-value-command`).
- There is no foreign-repository editor, no `writable` flag and no per-repo `base_sha` input.

### `Workspace` — pure readers over one flat entry

`point/1`, `slug/1`, `name/1`, `description/1`, `members/1`, `missing/1`, `nested/1`, `secondary/1`, `member_id/1`, `member_role/1`, `member_label/1`, `member_path/1`, `member_point/1`, `member_detail/1`, `primary_path/1`, `ref_string/1` — every reader is TOTAL (nil entry, blank field, string- or atom-keyed member maps) so a half-populated or unloaded workspace renders instead of raising.
The entry shape is the flat map from `EvoGit.VCT.workspace_entries/1,2`; the workspace identity and the admission value are always the POINT, never an OS path.

## Constraints

- Presentational only: no fetches, no RPC, no state — `ProjectsLive` (or `EvoDashWeb.WorkspaceSettingsComponent`) owns opening, creating, renaming and member mutation (off-process bodies in `live/projects_live/workspace_edit.ex`).
- Keyboard handling must sit on the event TARGET (LiveView does not walk ancestors): `palette_keydown` is bound on the overlay and the search input, and `phx-window-keydown` must not be added because Enter would then activate a workspace page-wide.
- Palette paint: `.project-palette-backdrop` and `.project-palette-overlay` are `position: fixed` children of `#project-omnibox`, so neither the wrapper nor any of its ancestors may carry `transform`, `filter`, `backdrop-filter`, `perspective`, `will-change` or `contain: paint`, and the wrapper's `phx-remove` exit stays opacity-only for that reason.
- Wording is `gettext`-wrapped with a zh_CN anchor comment where a meaning needs pinning (workspace, member, primary, VCT point); the point itself is rendered verbatim, never translated.
- Tests: `test/evo_dash_web/components/project_components_test.exs` pins the palette identity, the hook-only Browse buttons, the workspace member editor and the `target`/`phx-target` contract of `body/1` (absent for nil, `"42"` for a `%Phoenix.LiveComponent.CID{cid: 42}`; a bare pid has no `Phoenix.HTML.Safe` impl and raises).
