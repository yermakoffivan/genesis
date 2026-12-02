# Root HTML Layout

## Intent
`root.html.heex` provides the shared document layout for dashboard routes, including `/assistant` (the legacy `/help` route 302-redirects there), without page-specific chat markup.

## API Surface
The template renders a localized live title, relative tracked CSS/JS assets, CSRF and locale metadata, and favicon/mobile-web-app metadata.
The parent `layouts.ex` supplies the public `Layouts.workbench_root/1`, which opts in via `root(assign(assigns, :workbench_root?, true))`, and supplies `workbench_root_frame/1`.
The body renders `workbench_root_frame(assigns)` when `assigns[:workbench_root?]` is truthy and `@inner_content` otherwise.
The Workbench frame's static body child `#app-layout` carries desktop attributes (including `data-desktop="true"` in desktop mode) and page labels; the independent `WorkbenchShell` LiveView root and static `#workbench-page-host` are siblings inside it.
The shell chrome has `#workbench-chrome` and `#workbench-page-slot`, which takes the former place of `#main-scroll`.
The page host holds routed content.
The synchronous head script resolves light/dark/system themes before paint through `html[data-theme]` and `html[data-theme-mode]`, persists `phx:theme`, and applies `phx:set-theme`, OS and cross-tab changes immediately without a view transition.
The same script persists locale via `phx:locale` and a cookie, maintains RTL direction, and handles `phx:set-locale` and `phx:persist_locale` with distinct reload semantics.

## Constraints
Preserve the `@inner_content` fallback, CSRF metadata, tracked relative assets, `#favicon`, theme attributes/event names/storage keys, and locale metadata/event names/cookie behavior when polishing visuals.
The body uses `bg-base-200 text-base-content antialiased h-dvh overflow-hidden selection:bg-primary/30`; preserve its fixed viewport and hidden overflow.
`#shell-row` keeps the sidebar and workbench main area as siblings: `workbench.css` relies on `#sidebar + #workbench-left-resize` and `#sidebar ~ .workbench-main`.
The top bar's height is defined by `--shell-topbar-h` in `workbench.css`.
The in-flow desktop strip `#desktop-titlebar` is rendered by `EvoDashWeb.DesktopTitlebar.titlebar/1` and sized by `--shell-titlebar-h`; CSS offsets `#sidebar-mobile-toggle-wrap` and `#guide-panel` below it.
Keep `#sidebar` at `h-dvh lg:h-full` and `#sidebar-mobile-close` inside it in the compact `lg:hidden` header.
The desktop strip carries the brand in desktop mode, so the sidebar's `h-14` brand row is rendered only outside desktop mode.
Pages that need to fill their allotted height use `.shell-fill` (`height: 100%; min-height: 0`) and bound their children with `flex: 1 1 0; min-height: 0` instead of viewport units.
`.workbench-window-page` is the exception: it is the settings window's iframe document and sizes against that document's viewport.
Keep `viewport-fit=cover` and `interactive-widget=resizes-content` for mobile safe-area and keyboard-aware layout behavior.
The light/dark `theme-color` literals (`#f6f5f4` and `#242424`) match Adwaita shell chrome and should stay coordinated with theme CSS.
Page-specific simplification of `/assistant` belongs in the Home LiveView; sidebar/navigation chrome stays outside this directory.

## Routing Table
This directory has no child subdirectories.
