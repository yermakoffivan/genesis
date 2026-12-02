# Dashboard Layout Templates
## Intent
`root.html.heex` provides the shared dashboard document, including the standalone onboarding and settings iframe routes.
`chrome_frame.html.heex` renders the persistent Workbench chrome: desktop title bar, sidebar, tab rail, History and Git panel targets, and settings iframe dialog.
## API Surface
The root template renders a localized live title, tracked relative CSS/JS assets, CSRF and locale metadata, and favicon/mobile-web-app metadata.
`Layouts.workbench_root/1` opts into `workbench_root_frame/1` through `:workbench_root?`; the default root renders `@inner_content` unchanged.
The document's synchronous head script resolves light/dark/system themes before paint through `html[data-theme]` and `html[data-theme-mode]`, persists `phx:theme`, and applies `phx:set-theme`, OS and cross-tab changes immediately without a view transition.
The same script persists locale via `phx:locale` and a cookie, sets RTL direction, and handles `phx:set-locale` and `phx:persist_locale` with distinct reload semantics.
The workbench root renders static `#app-layout` with desktop attributes and translated control labels.
The stable independent `#workbench-shell` LiveView root and static `#workbench-page-host` are siblings inside `#app-layout`.
`Layouts.workbench_chrome/1` renders `#workbench-chrome[phx-hook=Workbench]` inside the shell from its projected route and shell data.
The routed page exposes route attributes, accent, and `data-workbench-shell-scope` on `#workbench-page` under the page host.
The routed LiveView owns ProjectGit and the GitHub owner, and the page-owned `#workbench-git-portal` displays the Git component inside the stable `#workbench-git` target in chrome.
## Constraints
Preserve the `@inner_content` fallback, CSRF metadata, tracked relative assets, `#favicon`, theme attributes/event names/storage keys, and locale metadata/event names/cookie behavior.
The body uses `bg-base-200 text-base-content antialiased h-dvh overflow-hidden selection:bg-primary/30`; preserve its fixed viewport and hidden overflow.
The top bar uses `--shell-topbar-h`, defined in `../../../../assets/css/workbench.css`.
`#workbench-page-slot` is an empty geometry marker in `.workbench-content-stack`; CSS and JS align the sibling page host to it and make the host inert when needed without relocating either LiveView root.
`#shell-row` keeps the sidebar, resizer, and workbench main area in one row: `workbench.css` relies on `#sidebar + #workbench-left-resize` and `#sidebar ~ .workbench-main`.
In desktop mode `#app-layout` gains `data-desktop="true"`, and `#desktop-titlebar` (the in-flow strip sized by `--shell-titlebar-h` and rendered by `EvoDashWeb.DesktopTitlebar.titlebar/1`) is the first child of `#workbench-chrome`, above `#shell-row`.
Keep `#sidebar` at `h-dvh lg:h-full` and `#sidebar-mobile-close` inside it in the compact `lg:hidden` header in desktop mode.
In desktop mode the strip carries the brand instead of the sidebar's `h-14` brand row, and CSS offsets `#sidebar-mobile-toggle-wrap` and `#guide-panel` below the strip.
The routed page keeps `#main-scroll` as its only page scroller, containing `#desktop-quit-hook` and `main#main-content`.
A page that must fill `main#main-content` uses `.shell-fill` (`height: 100%; min-height: 0`) and bounds its children with `flex: 1 1 0; min-height: 0`, not a viewport unit.
`.workbench-window-page` is the exception: it is the settings window's own iframe document and sizes against that document's viewport.
Keep `viewport-fit=cover` and `interactive-widget=resizes-content` for mobile safe-area and keyboard-aware layout behavior.
The light/dark `theme-color` literals (`#f6f5f4` and `#242424`) match Adwaita shell chrome and should stay coordinated with theme CSS.
Page-specific simplification of `/assistant` belongs in the Home LiveView; `../layouts.ex` provides the assigns and helpers used by `chrome_frame.html.heex`.
## Routing Table
This directory has no child subdirectories.
