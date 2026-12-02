# Root HTML Layout

## Intent
`root.html.heex` provides the shared document shell for every dashboard route, including `/assistant` (the legacy `/help` route 302-redirects there), without page-specific chat markup.

## API Surface
The template renders `@inner_content`, a localized live title, relative tracked CSS/JS assets, CSRF and locale metadata, and favicon/mobile-web-app metadata.
Its synchronous head script resolves light/dark/system themes before paint through `html[data-theme]` and `html[data-theme-mode]`, persists `phx:theme`, and applies `phx:set-theme`, OS and cross-tab changes immediately without a view transition.
The same script persists locale via `phx:locale` and a cookie, maintains RTL direction, and handles `phx:set-locale` and `phx:persist_locale` with distinct reload semantics.

## Constraints
Preserve `@inner_content`, CSRF metadata, tracked relative assets, `#favicon`, theme attributes/event names/storage keys, and locale metadata/event names/cookie behavior when polishing visuals.
The body uses `bg-base-200 text-base-content antialiased h-dvh overflow-hidden selection:bg-primary/30`; it bounds the viewport without becoming the page scroller.
Outside the workbench session, render `@inner_content` directly under `<body>` without adding a shell or scroll wrapper here.
The static Workbench frame in `layouts.ex` renders `#workbench-page-host` around the routed root first, followed by the independent `#workbench-shell` LiveView.
Phoenix LiveViewTest.ClientProxy v1.2.15 selects the first LiveView in document order, not the root marked `data-phx-main`, so the routed root must precede the shell.
Keep both roots and the shell's portal targets in the initial HTML; client CSS and JS own page-host positioning and stacking independently of document order.
Both `/welcome` and `/welcome/complete` use the workbench layout without special handling in this document template.
Workbench pages that fill `main#main-content` use `.shell-fill` rather than viewport units; `.workbench-window-page` instead sizes against its own iframe viewport.
Keep `viewport-fit=cover` and `interactive-widget=resizes-content` for mobile safe-area and keyboard-aware layout behavior.
The light/dark `theme-color` literals (`#f6f5f4` and `#242424`) match Adwaita shell chrome and should stay coordinated with theme CSS.
Page-specific simplification of `/assistant` belongs in the Home LiveView, while sidebar/navigation chrome belongs in the sibling `layouts.ex`, outside this directory.

## Routing Table
This directory has no child subdirectories.
