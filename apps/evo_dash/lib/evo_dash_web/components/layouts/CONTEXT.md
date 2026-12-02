# Dashboard Document and Workbench Chrome Templates

## Intent

`root.html.heex` is the shared document skeleton, while `chrome_frame.html.heex` renders persistent Workbench chrome for the routed workbench session.
The routed LiveView and `EvoDashWeb.WorkbenchShell` are independent siblings, not a page nested in the shell's LiveView.

## API Surface

`root.html.heex` renders `@inner_content` directly under `<body>` with the localized live title, relative tracked CSS/JS assets, CSRF and locale metadata, and favicon/mobile-web-app metadata in the document.
Its synchronous head script resolves light/dark/system themes before paint through `html[data-theme]` and `html[data-theme-mode]`, persists `phx:theme`, and applies `phx:set-theme`, OS and cross-tab changes immediately without a view transition.
The same script persists locale via `phx:locale` and a cookie, maintains RTL direction, and handles `phx:set-locale` and `phx:persist_locale` with distinct reload semantics.
`Layouts.workbench_root/1` wraps the document's routed content in a static `#app-layout` with localized control labels, a first child `#workbench-page-host` containing the routed root, and a sibling `#workbench-shell` LiveView seeded with the rendered route scope and locale.
`Layouts.workbench_chrome/1` renders `chrome_frame.html.heex` from the shell's projected assigns, including `#workbench-chrome` with the `Workbench` hook, sidebar sections, rail, Git and History controls, and the standalone Settings dialog.
`Layouts.app/1` renders `#workbench-page` with the routed page's metadata, content, feedback, project picker and Git owner, while `simple_nav` and `workbench_window` are separate framings without persistent chrome.
`#workbench-page` publishes the dock's TWO identities — `data-workbench-project` (the workspace point, else the repository point/OS path) and `data-workbench-git-project` (the OS checkout a Git surface may use, i.e. a workspace's primary member) — so the Git and History controls describe the SELECTION on every tab; the dock's labels read "Workspace history" and "Workspace Git".
The browser bridge reads routed metadata only from the committed page marker in the host and forwards its signed `data-workbench-shell-scope` token to `WorkbenchShell`, where `WorkbenchShell.Scope` binds it to the current page and transport.
The shell owns the empty `#workbench-git` and `#workbench-git-diff-host` destinations, not the routed components that render into them.

## Constraints

Preserve `@inner_content`, CSRF metadata, tracked relative assets, `#favicon`, theme attributes/event names/storage keys, and locale metadata/event names/cookie behavior when polishing visuals.
The body uses `bg-base-200 text-base-content antialiased h-dvh overflow-hidden selection:bg-primary/30`; it bounds the viewport without becoming the page scroller.
Keep the routed root first in DOM order and keep it in its host; CSS aligns the page over the shell's canvas tracks and empty `#workbench-page-slot` without reparenting the LiveView root.
`#shell-row` keeps the hamburger wrapper, `#sidebar-overlay`, `aside#sidebar`, `#workbench-left-resize`, and `.workbench-main` as siblings; CSS relies on `#sidebar + #workbench-left-resize` and `#sidebar ~ .workbench-main`.
The chrome's `.workbench-center` contains `header.workbench-top` (height from `--shell-topbar-h` in `../../../../assets/css/workbench.css`) and the separate `.workbench-content-stack` for the page slot and diff host.
In desktop mode `#app-layout[data-desktop="true"]` reserves `--shell-titlebar-h` for the in-flow `#desktop-titlebar`, rendered by `EvoDashWeb.DesktopTitlebar.titlebar/1` above `#shell-row`, rather than making the strip a direct child of the document frame.
The desktop strip carries the brand in place of the sidebar's `h-14` brand row, while the drawer close control remains `#sidebar-mobile-close` inside `aside#sidebar` in both modes.
The routed height chain runs from the bounded `#workbench-page-host` through the routed LiveView root and `#workbench-page` to `#main-scroll` (the only page scroller), then `#desktop-quit-hook` and `main#main-content`.
A page that must fill `main#main-content` uses `.shell-fill` (`height: 100%; min-height: 0`) and bounds its children with `flex: 1 1 0; min-height: 0`, not a viewport unit.
`.workbench-window-page` is the exception: the application's Settings iframe sizes and scrolls against its own document viewport.
Keep `viewport-fit=cover` and `interactive-widget=resizes-content` for mobile safe-area and keyboard-aware layout behavior.
The light/dark `theme-color` literals (`#f6f5f4` and `#242424`) match Adwaita shell chrome and should stay coordinated with theme CSS.
Page-specific markup, including Assistant and onboarding content, belongs in the routed LiveViews, not in the document or chrome templates.

## Routing Table

This directory has no child subdirectories.
