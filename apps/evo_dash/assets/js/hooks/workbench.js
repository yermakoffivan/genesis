import {projectPreview} from "./workbench_project_preview"
import {windowMethods, forwardSettingsEscape} from "./workbench_windows"
import {createPanelHost} from "./workbench_panel_dom"
import {initialPanelState, PANEL_OPEN} from "./workbench_panel"
import {closeTab as closeTabIn, restore as restoreTabs, safeHref as safeHrefBase, sameScope,
  PROJECT_SETTINGS_PATH} from "./workbench_tabs"
import {link, railMethods, TAB_KEY} from "./workbench_rail"
import {historyMethods} from "./workbench_history"
import {defaultDraftHref, exactHref, historyKey, navigationKind, navigationState, sameTabClick} from "./workbench_navigation"
import {itemIndexFor, menuTarget, nextIndex, placeMenu} from "./workbench_menu"
import {createWorkbenchPageBridge, dockSignatureInputs, draftSignatureInputs, readWorkbenchPage} from "./workbench_page"

const ACCENT_KEY = "genesis-workbench.accent"
const SIDEBAR_WIDTHS_KEY = "genesis-workbench.sidebar-widths"
const HISTORY_KEY = "genesis-workbench.history"
const GIT_KEY = "genesis-workbench.git"
const SIDEBAR_WIDTHS = {
  left: {default: 256, min: 192, max: 480},
  right: {default: 336, min: 264, max: 640},
}
const CENTER_MIN_WIDTH = 480
// The project shortcut context menu keeps this gap to every viewport edge.
const PROJECT_MENU_MARGIN = 8
const PROJECT_MENU_ITEM = '[role="menuitem"]:not([hidden])'
const PROJECT_MENU_SETTINGS = 'a[data-workbench-project-menu-action="settings"]'
let projectSidebarScrollTop = 0

function copyProjectSettingsLink(row, menu) {
  const source = row.querySelector("a.workbench-project-edit[href], a[data-workbench-project-window='settings'][href]")
  const settings = menu.querySelector(PROJECT_MENU_SETTINGS)
  if (!settings) return
  settings.hidden = !source
  for (const name of ["href", "data-phx-link", "data-phx-link-state"]) {
    const value = source?.getAttribute(name)
    if (value == null) settings.removeAttribute(name)
    else settings.setAttribute(name, value)
  }
}
function applyAccent(el, page = el) {
  const accent = read(localStorage, ACCENT_KEY, "") || page?.dataset.workbenchAccentDefault || el.dataset.workbenchAccentDefault
  if (!accent) return
  if (el.dataset.accentColor !== accent) el.dataset.accentColor = accent
  if (page && page.dataset.accentColor !== accent) page.dataset.accentColor = accent
}
const WIDE = "(min-width: 1280px)"
const route = (path, node, params = {}) => {
  const query = new URLSearchParams(params)
  if (node) query.set("node", node)
  return query.size ? path + "?" + query : path
}
const id = () => Array.from(crypto.getRandomValues(new Uint8Array(12)), byte =>
  byte.toString(16).padStart(2, "0")).join("")

function read(storage, key, fallback) {
  try { return JSON.parse(storage.getItem(key)) ?? fallback } catch { return fallback }
}

function write(storage, key, data) {
  try { storage.setItem(key, JSON.stringify(data)) } catch { /* use current page state */ }
}

const currentHref = () => exactHref(location)
function navigationHref(value) {
  if (!value) return null
  const url = new URL(value, location.href)
  return url.origin === location.origin ? exactHref(url) : null
}
const navigation = navigationState()
let mountedWorkbench
let navigationBound = false
const repaintPending = () => mountedWorkbench?.paintPending()

// LiveView can destroy the outgoing hook before it emits the navigation commit
// and mounts the destination. One document-level observer bridges that gap.
function bindNavigation() {
  if (navigationBound) return
  navigationBound = true
  const traverse = () => { navigation.traverse(currentHref()); repaintPending() }
  if (performance.getEntriesByType("navigation")[0]?.type === "back_forward") traverse()
  window.addEventListener("popstate", traverse, true)
  window.addEventListener("pageshow", event => { if (event.persisted) traverse() })
  window.addEventListener("hashchange", () => mountedWorkbench?.onNavigation())
  window.addEventListener("phx:before-navigate", event => {
    const href = navigationHref(event.detail?.href)
    if (event.detail?.pop || !href) return
    const revision = navigation.revision
    queueMicrotask(() => {
      if (event.defaultPrevented || navigation.revision !== revision) return
      if (href !== currentHref()) {
        navigation.start(href, repaintPending, true)
        repaintPending()
      } else if (navigation.reopenCurrent(href)) {
        repaintPending()
        mountedWorkbench?.onNavigation()
      }
    })
  })
  window.addEventListener("phx:page-loading-start", ({detail}) => {
    if (!["patch", "redirect"].includes(detail?.kind)) return
    const href = navigationHref(detail.to)
    if (!href) return
    navigation.start(href, repaintPending)
    repaintPending()
  })
  window.addEventListener("phx:navigate", ({detail}) => {
    if (navigationHref(detail?.href) !== currentHref()) return
    if (!detail.pop) navigation.commit(currentHref())
    repaintPending()
    mountedWorkbench?.onNavigation()
  })
}

// A persisted href may only be followed inside THIS dashboard; the rule itself
// is the tab store's (`workbench_tabs.js`), bound here to the live origin.
const safeHref = value => safeHrefBase(value, location.origin)

// --- Workbench: pure sync probe --------------------------------------------
// Decides whether `sync()` — the shell sweep — has to re-run after a LiveView
// patch. EVERY patch in the shell reaches `updated()`, while `sync()` is a set
// of full-subtree `querySelectorAll` walks plus per-row writes (the rail, every
// history row's current marker, the panel states, the Git label, the create
// menu), so running it per patch made CONTENT updates pay for the whole shell.
// After the independent width repair, the probe compares property reads (no
// `querySelectorAll`, no geometry) with the state recorded after the last sweep.
// Everything here is DOM-free (hooks/workbench.test.cjs slices this block).

// `undefined`, `null` and a missing field read the same, so no probe result depends on key order or `dataset` vs a literal.
function probeText(value) {
  return value === undefined || value === null ? "" : String(value)
}

// One workbench/sidebar list's shape: its name, child count, and the head and
// tail row identities (property reads, never a sweep).
// WHY count + head + tail is sufficient: the project sidebar is RECENCY-ordered
// (a mounted project is inserted or moved at the HEAD) and the ONE
// `[data-workbench-item]` history list is PAGED (append at the TAIL, a filter
// or kind change replaces the whole list), so a mid-list-only change keeping all
// three identical cannot occur; a history row's only hook-owned state is its
// current marker, which derives from {kind, item id}.
function probeListShape(list) {
  if (!list) return ["", "", "", ""]
  return [probeText(list.name), probeText(list.count),
    probeText(list.head), probeText(list.tail)]
}

// Everything `sync()` reads, as one comparable string: the page fields that
// decide the docks' scope (the DRAFT-only ones are excluded by
// `dockSignatureInputs/1` — `Overview.default_draft_path/1` returns nil as soon
// as the URL names a tab, so a tab switch rewrites them without touching the
// project, the node or the Git pane), the Git pane's own inputs (the diff title
// that creates the diff tab, the branch label, the scope `syncGitStatus`
// refreshes on), the sidebar flags `syncEmptyState` reads, the JS-written
// re-render marker, and the list shapes.
// THE RESET MARKER: `applyAccent` writes `data-accent-color` on this element (the
// server renders the accent too, so the two differ exactly when localStorage
// carries an override) and `renderTabs` writes `data-signature` on the rail,
// which the server never renders — and the rail is `phx-update="ignore"`, so a
// missing marker means a NEW element (a re-rendered header), exactly the case
// the sweep has to repaint.
function syncStateSignature(state) {
  if (!state) return ""
  const data = state.dataset || {}
  const git = state.git || {}
  const lists = Array.isArray(state.lists) ? state.lists : []
  return JSON.stringify([
    dockSignatureInputs(data),
    probeText(git.diff), probeText(git.head), probeText(git.scope),
    probeText(git.target),
    probeText(state.projectsLoading), probeText(state.historyEmpty),
    probeText(state.accent), probeText(state.tabsMarked),
    lists.map(probeListShape),
  ])
}

// The DOCK's own scope: the node, the project (path and point), the History
// scope-resolution flag and the Git pane's refresh scope. ONLY these inputs may
// reset an open right dock — its open flags, its reserved width, its applied
// panel state, its content and the recorded History scroll offset. The tab
// identity (task, session, title, page) and every draft field are deliberately
// absent: a tab switch changes them without touching the dock's scope.
function dockScopeSignature(state) {
  if (!state) return ""
  const data = state.dataset || {}
  const git = state.git || {}
  return JSON.stringify([
    probeText(data.workbenchNode), probeText(data.workbenchProject),
    probeText(data.workbenchProjectPoint), probeText(data.workbenchHistoryScopePending),
    probeText(git.scope), probeText(git.target),
  ])
}

// A tab switch, a new title or a draft repaint keeps the dock scope: the sweep
// then REPAIRS the shell without re-deciding the right docks.
function sameDockScope(state, applied) {
  return dockScopeSignature(state) === dockScopeSignature(applied)
}

// The planner `updated()` uses. `applied` is the state recorded at the end of the
// last sweep, so a first mount is always dirty, exactly like `sidebar_collapse.js`.
// Total: a missing state is "nothing to fix" and never throws.
function workbenchSyncNeeded(state, applied) {
  if (!state) return false
  if (!applied) return true
  return syncStateSignature(state) !== syncStateSignature(applied)
}
// Workbench hook: the DOM half below only READS those inputs and executes the
// sweep — every decision stays in the pure block above.

const Workbench = {
  ...railMethods,
  ...historyMethods,
  ...windowMethods,

  layoutRoot() { return this.layout || this.el },

  pageSnapshot() { return readWorkbenchPage(this.layoutRoot()) },

  pageRoot(page = this.pageSnapshot()) {
    // Do not search the shell for a missing routed owner. The layout fallback
    // is only for a legacy embedded page (including pre-split fixture DOM).
    return page.element || (this.layoutRoot() === this.el ? this.el : null)
  },

  // Every `workbench:section` signal (the `WorkbenchSection` hook on the Recent
  // projects, History, composer and Git sections, the Git diff portal's removal,
  // and the project-preview handoff timeout) converges here. Independent
  // sections patch their own LiveView, so they go through the SAME probe as
  // `updated()`: an unchanged dock scope, node, project, Git pane and list shape
  // takes the cheap repair path and never re-runs the shell sweep. Only the
  // project-preview handoff (`workbenchForce`, which ends on its own timer with
  // no section patch to observe) forces the whole sweep — its overlay and the
  // center's `inert` derive from `previewTab`.
  handleSection(event) {
    if (!this.el.isConnected) return
    const page = this.pageSnapshot()
    if (event.target === page.element) this.pageBridge.syncPage()
    else this.sync({patch: true, page, force: Boolean(event.workbenchForce)})
  },

  mounted() {
    this.layout = this.el.closest?.("#app-layout") || this.el
    // The persisted list is untrusted input the store normalises and re-keys.
    this.navigation = navigation
    this.mountHistory(mountedWorkbench)
    mountedWorkbench = this
    bindNavigation()
    this.tabs = restoreTabs(read(sessionStorage, TAB_KEY, []), safeHref)
    this.persistTabs()
    this.media = matchMedia(WIDE)
    this.reduceMotion = matchMedia("(prefers-reduced-motion: reduce)")
    this.panelHost = createPanelHost(() => Boolean(this.reduceMotion?.matches))
    this.panelReady = false
    // Saved dock choices belong to desktop; a new overlay always starts closed.
    const restoreDock = key => this.media.matches &&
      initialPanelState(read(sessionStorage, key, null)) === PANEL_OPEN
    this.historyOpen = restoreDock(HISTORY_KEY)
    this.gitOpen = restoreDock(GIT_KEY)
    this.gitLoadedScope = null
    this.sidebarWidths = read(localStorage, SIDEBAR_WIDTHS_KEY, {})
    // The shell fills the viewport; no descendant or shell layout read is
    // needed to restore widths, even when a patch has just removed them.
    this.sidebarViewportWidth = window.innerWidth
    this.sidebarDrag = null
    // Collapse and dock transitions can resize the rail after synchronous sync.
    this.railObserver = typeof ResizeObserver === "function"
      ? new ResizeObserver(() => {
        this.syncTabOverflow()
        this.syncPreviewPosition()
      }) : null
    this.onViewportResize = () => {
      this.closeProjectMenu()
      this.sidebarViewportWidth = window.innerWidth
      this.syncSidebarWidths()
      this.syncPreviewPosition()
      this.positionCreateMenu()
      this.syncHistoryScroll()
      this.syncTabOverflow()
    }
    this.onResize = () => {
      // A narrower viewport makes the docked panel an overlay drawer — and that is not a remembered preference.
      this.closeProjectMenu()
      if (!this.media.matches) {
        this.historyOpen = false
        this.gitOpen = false
      }
      this.sidebarViewportWidth = window.innerWidth
      this.syncSidebarWidths()
      this.syncHistoryPanel()
      this.syncTabOverflow()
    }
    this.onClick = event => this.click(event)
    this.onPointerDown = event => {
      this.pressedBackdrop = event.target.matches("dialog.workbench-window[open]") ? event.target : null
      this.beginSidebarResize(event)
    }
    this.onPointerMove = event => this.moveSidebarResize(event)
    this.onPointerEnd = event => this.endSidebarResize(event)
    this.onCreateToggle = event => {
      if (event.target.id === "workbench-create" && event.target.open) this.positionCreateMenu()
      if (event.target.id === "workbench-tabs-overflow" && event.target.open) this.renderOverflowTabs()
    }
    this.onOutsideCreate = event => {
      const menu = this.el.querySelector("#workbench-create[open]")
      if (menu && !menu.contains(event.target)) menu.open = false
      const overflow = this.el.querySelector("#workbench-tabs-overflow[open]")
      if (overflow && !overflow.contains(event.target)) overflow.open = false
    }
    this.onProjectContextMenu = event => this.projectContextMenu(event)
    // ONE dismiss handler for both document gestures: a press or a click outside
    // the menu. Registered twice with the SAME function so teardown removes both.
    this.onProjectMenuOutside = event => {
      const menu = this.projectMenu()
      if (!menu || menu.hidden || menu.contains?.(event.target)) return
      this.closeProjectMenu()
    }
    this.onProjectMenuScroll = () => this.closeProjectMenu()
    // Middle click PINS a preview tab (the only keep-open gesture): no autoscroll, no new tab.
    this.onTabMouseDown = event => {
      if (event.button === 1 && event.target.closest("#workbench-tabs .workbench-tab")) event.preventDefault()
    }
    this.onTabAuxClick = event => {
      const item = event.button === 1 && event.target.closest("#workbench-tabs .workbench-tab")
      if (!item?.dataset.tabKey) return
      event.preventDefault()
      event.stopPropagation()
      this.pinTab(item.dataset.tabKey)
    }
    this.onKey = event => {
      // The project shortcut context menu owns the keys while it is open (and the
      // two context-menu gestures while it is closed) — everything else is ours.
      if (this.projectMenuKey(event)) return
      if (this.resizeSidebarWithKey(event)) return
      if (this.cycleTabWithKey(event)) return
      if (this.openPaletteWindow(event)) return
      if (event.key !== "Escape" || event.defaultPrevented) return
      const overflow = event.target.closest("#workbench-tabs-overflow[open]")
      if (overflow) {
        overflow.open = false
        overflow.querySelector("summary")?.focus()
        event.preventDefault()
        return
      }
      const create = event.target.closest("#workbench-create[open]")
      if (create) {
        create.open = false
        create.querySelector("summary")?.focus()
        event.preventDefault()
      } else if (this.gitDiff && !this.layout.hasAttribute("data-workbench-history-drawer-open") &&
          !this.layout.hasAttribute("data-workbench-sidebar-drawer-open") && !event.target.closest("dialog[open]")) {
        this.closeGitDiff()
        event.preventDefault()
      } else if (this.project && (this.gitOpen || this.historyOpen && !this.media.matches) &&
          !event.target.closest("dialog[open]")) {
        if (this.gitOpen) this.setGit(false, true)
        else this.setHistory(false, true)
        event.preventDefault()
      }
    }
    this.onNavigation = () => { if (this.el.isConnected) this.sync() }
    // An arrow so `this` stays the hook: the listener is called with the layout as
    // its `this`.
    this.onSection = event => this.handleSection(event)
    this.onStorage = event => {
      if (event.key === ACCENT_KEY) applyAccent(this.layout, this.pageRoot())
      if (event.key === SIDEBAR_WIDTHS_KEY && !this.sidebarDrag) {
        this.sidebarWidths = read(localStorage, SIDEBAR_WIDTHS_KEY, {})
        if (this.syncSidebarWidths()) this.syncTabOverflow()
      }
    }
    this.projectSidebarNav = this.el.querySelector(".workbench-sidebar-nav")
    this.onProjectSidebarScroll = () => {
      projectSidebarScrollTop = this.projectSidebarNav.scrollTop
    }
    this.projectSidebarNav?.addEventListener("scroll", this.onProjectSidebarScroll)

    this.mountWindows()
    this.layout.addEventListener("click", this.onClick)
    this.el.addEventListener("mousedown", this.onTabMouseDown)
    this.el.addEventListener("auxclick", this.onTabAuxClick)
    this.layout.addEventListener("pointerdown", this.onPointerDown)
    this.el.addEventListener("pointermove", this.onPointerMove)
    for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) this.el.addEventListener(type, this.onPointerEnd)
    this.el.addEventListener("toggle", this.onCreateToggle, true)
    window.addEventListener("resize", this.onViewportResize)
    document.addEventListener("click", this.onOutsideCreate)
    // The project shortcut context menu. `scroll` is registered in the CAPTURE
    // phase (native scroll does not bubble) and removed with the same flag.
    this.el.addEventListener("contextmenu", this.onProjectContextMenu)
    document.addEventListener("pointerdown", this.onProjectMenuOutside)
    document.addEventListener("click", this.onProjectMenuOutside)
    window.addEventListener("scroll", this.onProjectMenuScroll, true)
    this.onSidebarDrawer = () => this.syncPageInert()
    this.layout.addEventListener("workbench:sidebar-drawer", this.onSidebarDrawer)
    this.layout.addEventListener("workbench:section", this.onSection)
    this.layout.addEventListener("keydown", this.onKey)
    this.media.addEventListener("change", this.onResize)
    window.addEventListener("storage", this.onStorage)
    this.appliedSyncState = undefined
    this.pageBridge = createWorkbenchPageBridge({
      layout: this.layout,
      onChange: page => { if (this.el.isConnected) this.sync({patch: true, page}) },
      sendScope: token => this.pushEvent("workbench_scope", {token}),
    })
    this.pageBridge.syncPage()
    if (!this.appliedSyncState) this.sync()
    if (this.projectSidebarNav) this.projectSidebarNav.scrollTop = projectSidebarScrollTop
  },

  updated() {
    this.sync({patch: true})
    this.syncPreviewPosition()
  },

  reconnected() { this.pageBridge.reconnected() },

  disconnected() {
    this.pageBridge?.disconnected()
    if (mountedWorkbench === this) navigation.disconnect()
    this.paintPending()
  },

  destroyed() {
    this.paintHistoryPending(null)
    this.destroyHistory(mountedWorkbench === this)
    this.projectSidebarNav?.removeEventListener("scroll", this.onProjectSidebarScroll)
    this.pageBridge.destroy()
    this.destroyWindows()
    this.layout.removeEventListener("click", this.onClick)
    this.el.removeEventListener("mousedown", this.onTabMouseDown)
    this.el.removeEventListener("auxclick", this.onTabAuxClick)
    this.layout.removeEventListener("pointerdown", this.onPointerDown)
    this.el.removeEventListener("pointermove", this.onPointerMove)
    for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) this.el.removeEventListener(type, this.onPointerEnd)
    this.el.removeEventListener("toggle", this.onCreateToggle, true)
    window.removeEventListener("resize", this.onViewportResize)
    document.removeEventListener("click", this.onOutsideCreate)
    this.el.removeEventListener("contextmenu", this.onProjectContextMenu)
    document.removeEventListener("pointerdown", this.onProjectMenuOutside)
    document.removeEventListener("click", this.onProjectMenuOutside)
    window.removeEventListener("scroll", this.onProjectMenuScroll, true)
    this.layout.removeEventListener("workbench:sidebar-drawer", this.onSidebarDrawer)
    this.layout.removeEventListener("workbench:section", this.onSection)
    this.layout.removeEventListener("keydown", this.onKey)
    this.media.removeEventListener("change", this.onResize)
    if (mountedWorkbench === this) {
      this.setHistoryDrawer(false, null)
      mountedWorkbench = null
    }
    window.removeEventListener("storage", this.onStorage)
    this.railObserver?.disconnect()
    this.panelHost.destroy()
    // Release the preview snapshot cache + its shadow-DOM host — but NEVER mid
    // handoff: `release()` clears a pending handoff, and the host lives on
    // `document.body`, OUTSIDE this hook's element, so a project switch keeps
    // painting the old window. In flight ⟺ the body carries the marker (set by
    // `show()`, cleared by `clear()`/`sync()`).
    if (!document.body.hasAttribute("data-workbench-project-switching")) projectPreview.release()
  },

  sync({patch = false, force = false, page = this.pageSnapshot()} = {}) {
    const {data, element} = page
    const owner = this.pageRoot(page)
    if (element !== this.pageElement) {
      // The persistent shell must not return focus into an outgoing route.
      this.afterGitDiff = null
      this.focusGitDiff = false
      this.pressedBackdrop = null
      this.pageElement = element
    }
    // A morph can reset widths/ARIA without changing any of the sweep inputs.
    // Restore them before probing or letting the panels, rail or preview measure.
    const widthChanged = this.syncSidebarWidths()
    const gitContent = this.gitContent(owner)
    const state = this.syncState(data, owner, gitContent)
    // A replacement of the Git pane's own element, a changed probe input or a
    // forced repair is the ONLY reason to spend the shell sweep.
    const dirty = force || gitContent !== (this.syncedGitContent ?? null) ||
      workbenchSyncNeeded(state, this.appliedSyncState)
    if (patch && !dirty) {
      // The cheap path still repairs what a patch can reset — the dock markup
      // (`hidden` + `data-panel-state`), its recorded scroll and the routed
      // scroller's `inert` — without re-deciding any of them. The dock half reads
      // the dock scope only, so the applied open flags survive; a clean patch
      // reads two properties and spends no geometry.
      if (this.historyScopePending(owner)) this.syncHistoryPanel()
      else {
        if (this.panelMarkupReset()) this.syncHistoryPanel(false)
        this.syncHistoryScroll()
        this.syncPageInert(page.scroll)
      }
      this.syncTabOverflow({onlyIfReplaced: !widthChanged})
      this.paintHistoryPending()
      this.syncDraftInputs(data)
      return
    }
    applyAccent(this.layoutRoot(), owner)
    this.node = data.workbenchNode || ""
    this.project = data.workbenchProject || ""
    this.syncedGitContent = gitContent
    this.gitDiff = gitContent?.dataset.workbenchGitDiff
    this.rows = Array.from(this.el.querySelectorAll("[data-workbench-item]"))
    const locations = this.el.querySelectorAll("[data-workbench-project][href]")
    const projectLink = Array.from(locations).find(anchor =>
      anchor.dataset.workbenchNode === this.node &&
      (anchor.dataset.workbenchProjectPoint || anchor.dataset.workbenchProject) === (data.workbenchProjectPoint || this.project))
    this.projectLabel = projectLink?.dataset.workbenchProjectName
    this.projectName = this.projectLabel || this.project.split(/[\\/]/).filter(Boolean).at(-1)
    this.captureTab(data)
    this.previewTab = projectPreview.sync(this.layoutRoot(), this.currentTab, owner)
    // Seed the dock before measuring the rail; on mount there is no entrance.
    // A sweep whose DOCK scope did not change (a tab switch, a new title, a draft
    // repaint) repairs the dock markup through the panel host instead of
    // resetting the open flags, the reserved width or the scroll offset.
    this.syncHistoryPanel(this.panelReady, {scopeChanged: !sameDockScope(state, this.appliedSyncState)})
    this.panelReady = true
    if (!this.renderTabs()) this.syncTabOverflow()
    this.renderHistory()
    this.syncEmptyState()
    this.syncGitStatus()
    this.syncGitDiffFocus()
    this.positionCreateMenu()
    // The probe's baseline, taken once every marker of this sweep is in place.
    this.appliedSyncState = this.syncState(data, owner, gitContent)
    this.appliedDraftInputs = JSON.stringify(draftSignatureInputs(data))
    this.settleActivation()
    this.maybeOpenDefaultDraft(data)
  },

  // The three draft-only page fields (see `dockSignatureInputs/1`) never dirty
  // the shell sweep, but they still drive their own consumers: the rail aliases
  // a chat tab to its draft id (`captureTab`) and the server-provided default
  // draft may open once. Compared on their own, so a draft-only patch — which is
  // what every tab switch produces — costs exactly those repairs.
  syncDraftInputs(data = this.pageSnapshot().data) {
    const draft = JSON.stringify(draftSignatureInputs(data))
    if (draft === this.appliedDraftInputs) return
    if (this.appliedDraftInputs !== undefined) {
      this.captureTab(data)
      this.renderTabs()
      this.renderHistory()
    }
    this.appliedDraftInputs = draft
    this.maybeOpenDefaultDraft(data)
  },

  // The probe inputs for `updated()` (pure block above): property reads only —
  // one `querySelector` per marker family, and child count + head/tail per list.
  syncState(data, page, gitContent) {
    const el = this.el
    const git = gitContent?.dataset || {}
    const side = el.querySelector("#workbench-projects")?.dataset || {}
    const history = el.querySelector("#workbench-history-content")
    const lists = []
    // The paged history item list. Its children include the optional "Load
    // more" button, which is why the shape records the raw head/tail children
    // (a button carries no item id) — any page append or list replacement moves
    // the count or the tail.
    const rows = history?.querySelector("#workbench-history-rows")
    if (rows) {
      lists.push({
        name: "items", count: rows.childElementCount,
        head: rows.firstElementChild?.dataset.itemId,
        tail: rows.lastElementChild?.dataset.itemId,
      })
    }
    // The recency-ordered project sidebar list: `syncEmptyState` reads whether
    // it has rows.
    const projectList = el.querySelector(".workbench-project-list")
    if (projectList) {
      const path = row => row?.querySelector(".workbench-project-link")?.dataset.workbenchProject
      lists.push({
        name: "projects", count: projectList.childElementCount,
        head: path(projectList.firstElementChild),
        tail: path(projectList.lastElementChild),
      })
    }
    return {
      dataset: data,
      git: {
        diff: git.workbenchGitDiff, head: git.workbenchGitHead,
        scope: git.workbenchGitScope, target: git.workbenchGitTarget,
      },
      projectsLoading: side.workbenchProjectsLoading,
      historyEmpty: history?.dataset.workbenchHistoryEmpty,
      accent: JSON.stringify([this.layoutRoot().dataset.accentColor, page?.dataset.accentColor]),
      tabsMarked: el.querySelector("#workbench-tabs")?.dataset.signature,
      lists,
    }
  },

  positionCreateMenu() {
    const menu = this.el.querySelector("#workbench-create[open] .workbench-create-menu")
    if (!menu) return
    menu.style.removeProperty("--workbench-create-menu-shift")
    const {left, right} = menu.getBoundingClientRect()
    const margin = 8
    const center = this.el.querySelector(".workbench-center").getBoundingClientRect()
    const overflow = right - (center.right - margin)
    const shift = Math.max(center.left + margin - left, -Math.max(0, overflow))
    if (shift) menu.style.setProperty("--workbench-create-menu-shift", `${shift}px`)
  },

  sidebarBounds() {
    const {left, right} = SIDEBAR_WIDTHS
    const room = this.sidebarViewportWidth - CENTER_MIN_WIDTH
    const leftMax = Math.min(left.max, room - (this.media.matches ? right.min : 0))
    const leftWidth = this.sidebarWidth("left", leftMax)
    const rightMax = this.media.matches ? Math.min(right.max, room - leftWidth) : right.max
    const rightWidth = this.sidebarWidth("right", rightMax)
    return {
      left: {
        width: leftWidth, min: left.min,
        max: Math.max(left.min, this.media.matches ? Math.min(left.max, room - rightWidth) : leftMax),
      },
      right: {width: rightWidth, min: right.min, max: Math.max(right.min, rightMax)},
    }
  },

  sidebarWidth(side, max) {
    const limits = SIDEBAR_WIDTHS[side]
    const saved = this.sidebarWidths[side]
    const width = Number.isFinite(saved) ? saved : limits.default
    return Math.max(limits.min, Math.min(max, Math.round(width)))
  },

  syncPreviewPosition() {
    if (this.previewTab) projectPreview.reposition(this.layoutRoot(), this.pageRoot())
  },

  syncSidebarWidths() {
    let changed = false
    const {style, dataset} = this.layoutRoot()
    if (this.sidebarDrag && dataset.workbenchResizing !== this.sidebarDrag.side) {
      dataset.workbenchResizing = this.sidebarDrag.side
    }
    for (const [side, {width, min, max}] of Object.entries(this.sidebarBounds())) {
      const property = `--workbench-${side}-width`
      const pixels = `${width}px`
      if (style.getPropertyValue(property) !== pixels) {
        style.setProperty(property, pixels)
        changed = true
      }
      const handle = this.el.querySelector(`#workbench-${side}-resize`)
      if (!handle) continue
      for (const [name, number] of [["aria-valuemin", min], ["aria-valuemax", max], ["aria-valuenow", width]]) {
        const value = String(number)
        if (handle.getAttribute(name) !== value) handle.setAttribute(name, value)
      }
    }
    if (changed) this.syncPreviewPosition()
    return changed
  },

  sidebarDirection(side) {
    const rtl = getComputedStyle(this.layoutRoot()).direction === "rtl"
    return (side === "left") !== rtl ? 1 : -1
  },

  beginSidebarResize(event) {
    const handle = event.target.closest("[data-workbench-resize]")
    if (!handle || event.button !== 0 || this.sidebarDrag) return
    const side = handle.dataset.workbenchResize
    event.preventDefault()
    handle.focus({preventScroll: true})
    handle.setPointerCapture(event.pointerId)
    this.sidebarDrag = {
      pointer: event.pointerId, side, origin: event.clientX,
      ...this.sidebarBounds()[side], direction: this.sidebarDirection(side),
    }
    this.layoutRoot().dataset.workbenchResizing = side
  },

  moveSidebarResize(event) {
    const drag = this.sidebarDrag
    if (drag?.pointer !== event.pointerId) return
    const width = drag.width + (event.clientX - drag.origin) * drag.direction
    this.setSidebarWidth(drag.side, width, drag)
  },

  endSidebarResize(event) {
    if (this.sidebarDrag?.pointer !== event.pointerId) return
    this.sidebarDrag = null
    delete this.layoutRoot().dataset.workbenchResizing
    write(localStorage, SIDEBAR_WIDTHS_KEY, this.sidebarWidths)
  },

  resizeSidebarWithKey(event) {
    const side = event.target.dataset.workbenchResize
    if (!side || !["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key)) return false
    const bounds = this.sidebarBounds()[side]
    const direction = event.key === "ArrowRight" ? 1 : -1
    const width = event.key === "Home" ? bounds.min : event.key === "End" ? bounds.max :
      bounds.width + direction * this.sidebarDirection(side) * 16
    this.setSidebarWidth(side, width, bounds)
    write(localStorage, SIDEBAR_WIDTHS_KEY, this.sidebarWidths)
    event.preventDefault()
    return true
  },

  setSidebarWidth(side, width, {min, max}) {
    const {left, right} = this.sidebarBounds()
    this.sidebarWidths = {left: left.width, right: right.width, [side]: Math.max(min, Math.min(max, width))}
    if (this.syncSidebarWidths()) this.syncTabOverflow()
    this.positionCreateMenu()
  },

  syncEmptyState() {
    const idle = this.pageRoot()?.querySelector("#workbench-idle")
    const sidebar = this.el.querySelector("#workbench-projects")
    if (idle && sidebar) {
      const hasProject = Boolean(this.project || sidebar.querySelector("[data-workbench-project-row]"))
      idle.querySelector("[data-workbench-idle-projects]").hidden =
        hasProject || sidebar.dataset.workbenchProjectsLoading === "true"
      idle.querySelector("[data-workbench-idle-window]").hidden = !hasProject
    }
    const create = this.el.querySelector("#workbench-create-toggle")
    const emptyHistory = this.el.querySelector("#workbench-history-content")?.dataset.workbenchHistoryEmpty === "true"
    if (create) {
      if (this.project && !this.currentTab && !this.gitDiff && idle && emptyHistory) create.dataset.workbenchAttention = "true"
      else delete create.dataset.workbenchAttention
    }
  },

  setHistory(open, focus = false) {
    this.historyOpen = open
    if (this.media.matches) write(sessionStorage, HISTORY_KEY, open)
    this.syncHistoryPanel()
    if (focus) {
      if (open) this.el.querySelector("[data-workbench-close-history]")?.focus()
      else this.focusAfterRightDrawer(this.el.querySelector("#workbench-history-toggle"))
    }
  },

  gitContent(page = this.pageRoot()) {
    // A portal's DOM sits under chrome but its component belongs to the page.
    // Never push to outgoing teleported content after the owner was removed.
    if (!page || (this.layoutRoot() !== this.el && !page.querySelector("#workbench-git-portal"))) return null
    return this.el.querySelector("#workbench-git-content") || null
  },

  syncGitStatus() {
    const content = this.gitContent()
    const label = this.el.querySelector("#workbench-git-toggle-label")
    if (!content || !label) {
      this.gitLoadedContent = this.gitLoadedScope = null
      return
    }
    const branch = content.dataset.workbenchGitHead
    const title = branch ? `Git · ${branch}` : "Git"
    label.textContent = title
    label.parentElement.title = title
    const scope = JSON.stringify([content.dataset.workbenchGitScope, content.dataset.workbenchGitTarget])
    if (this.gitOpen && (this.gitLoadedContent !== content || this.gitLoadedScope !== scope)) {
      this.gitLoadedContent = content
      this.gitLoadedScope = scope
      this.pushEventTo(content, "git_refresh", {})
    }
  },

  setGit(open, focus = false) {
    this.gitOpen = open
    if (open && !this.gitDiff) this.gitLoadedScope = null
    if (this.media.matches) write(sessionStorage, GIT_KEY, open)
    this.syncHistoryPanel()
    this.syncGitStatus()
    if (focus) {
      if (open) this.el.querySelector("[data-workbench-close-git]")?.focus()
      else this.focusAfterRightDrawer(this.el.querySelector("#workbench-git-toggle"))
    }
  },

  closeGitDiff(restoreFocus) {
    const page = this.pageRoot()
    const content = this.gitContent(page)
    if (!content) return
    const href = location.href
    this.afterGitDiff = () => {
      if (!this.el.isConnected || this.pageRoot() !== page || location.href !== href) return
      if (restoreFocus) restoreFocus()
      else {
        const control = this.el.querySelector("#workbench-tabs .is-current .workbench-tab-link") ||
          this.el.querySelector("#workbench-git-toggle")
        control?.focus({preventScroll: true})
      }
    }
    this.pushEventTo(content, "git_close_diff", {})
  },

  syncPageInert(scroll = this.pageSnapshot().scroll) {
    if (this.pageScroll !== scroll) {
      if (this.pageScroll?.inert) this.pageScroll.inert = false
      this.pageScroll = scroll
    }
    if (!scroll) return
    // The routed scroll area is a sibling of chrome, not its descendant.
    // Reconcile every blocker together so dismissing one cannot undo another.
    const inert = Boolean(this.gitDiff || this.previewTab) ||
      this.layout.hasAttribute("data-workbench-sidebar-drawer-open") ||
      this.layout.hasAttribute("data-workbench-history-drawer-open")
    if (Boolean(scroll.inert) !== inert) scroll.inert = inert
  },

  syncGitDiffFocus() {
    const title = this.el.querySelector("#workbench-git-diff-title")
    if (!this.gitDiff && this.afterGitDiff) {
      const restore = this.afterGitDiff
      this.afterGitDiff = null
      queueMicrotask(restore)
    }
    if (this.gitDiff && title && this.focusGitDiff) {
      this.focusGitDiff = false
      title.focus({preventScroll: true})
    }
  },

  // THE project shortcut context menu is server-rendered ONCE inside the project
  // section and is absent on history-only pages, so it is looked up per use: a
  // patch can replace the node and a cached reference would go stale.
  projectMenu() {
    return this.el.querySelector("#workbench-project-menu")
  },

  // Right click on a project row (delegated on the shell). Editable targets keep
  // their native menu, so a field inside a row stays usable.
  projectContextMenu(event) {
    const row = event.target.closest?.("[data-workbench-project-row]")
    if (!row) return
    if (event.target.closest?.("input, textarea, select, [contenteditable]")) return
    event.preventDefault()
    this.openProjectMenu(row, {x: event.clientX, y: event.clientY})
  },

  // Copy the row identity and its exact server-rendered destinations.
  openProjectMenu(row, {x, y}) {
    const menu = this.projectMenu()
    const link = row?.querySelector("a.workbench-project-link")
    if (!menu || !link) return
    const data = link.dataset || {}
    // ONE resolver for the row's identity: the point is the identity, the path is
    // its legacy alias (see ./workbench_menu.js).
    const target = menuTarget(data)
    menu.dataset.workbenchProject = target.workbenchProject
    menu.dataset.workbenchProjectPoint = target.workbenchProjectPoint
    menu.dataset.workbenchProjectName = target.workbenchProjectName
    menu.dataset.workbenchProjectNode = target.workbenchProjectNode
    // The server-rendered placeholder `#` becomes the row's real destination; the
    // row's own anchor still does the navigating (see activateProjectMenuItem).
    menu.querySelector('[data-workbench-project-menu-action="open"]')
      ?.setAttribute("href", link.getAttribute("href") || "#")
    copyProjectSettingsLink(row, menu)
    menu.hidden = false
    const rect = menu.getBoundingClientRect?.() || {}
    const {left, top} = placeMenu({
      x, y, width: rect.width, height: rect.height,
      viewport: {width: window.innerWidth, height: window.innerHeight},
      margin: PROJECT_MENU_MARGIN,
    })
    menu.style.left = left + "px"
    menu.style.top = top + "px"
    this.menuRow = row
    menu.querySelector(PROJECT_MENU_ITEM)?.focus()
  },

  closeProjectMenu({restoreFocus = false} = {}) {
    const menu = this.projectMenu()
    if (!menu || menu.hidden) return
    menu.hidden = true
    const row = this.menuRow
    this.menuRow = null
    if (restoreFocus) row?.querySelector("a.workbench-project-link")?.focus({preventScroll: true})
  },

  // One keyboard entry point, called FIRST from `onKey`: an open menu owns the
  // arrows / Home / End / Escape / Tab, a closed one only the two context-menu
  // gestures on a focused project row.
  projectMenuKey(event) {
    const menu = this.projectMenu()
    if (menu && !menu.hidden) return this.projectMenuOpenKey(event, menu)
    const row = event.target.closest?.("[data-workbench-project-row]")
    if (!row) return false
    if (event.key !== "ContextMenu" && !(event.key === "F10" && event.shiftKey)) return false
    const link = row.querySelector("a.workbench-project-link")
    if (!link) return false
    const rect = link.getBoundingClientRect?.() || {}
    event.preventDefault()
    this.openProjectMenu(row, {x: rect.left, y: rect.bottom})
    return true
  },

  projectMenuOpenKey(event, menu) {
    if (event.key === "Escape") {
      event.preventDefault()
      this.closeProjectMenu({restoreFocus: true})
      return true
    }
    // Tab keeps its native focus move; only the menu is dismissed.
    if (event.key === "Tab") {
      this.closeProjectMenu()
      return false
    }
    const items = Array.from(menu.querySelectorAll(PROJECT_MENU_ITEM))
    const current = this.projectMenuItemIndex(items)
    let index = itemIndexFor(event.key, items.length)
    if (event.key === "ArrowDown") index = nextIndex(current, items.length, 1)
    else if (event.key === "ArrowUp") index = nextIndex(current, items.length, -1)
    // Leave activation keys to the focused link.
    if (index < 0) return false
    event.preventDefault()
    items[index].focus()
    return true
  },

  projectMenuItemIndex(items) {
    return items.indexOf(document.activeElement)
  },

  switchProject(tab) {
    const current = this.tabs.find(entry => entry.key === this.currentTab)
    const projectChanges = !tab || !sameScope(tab, {node: this.node, projectPath: this.project})
    if (!projectChanges && !this.previewTab) return

    const layout = this.layoutRoot()
    const page = this.pageRoot()
    projectPreview.remember(layout, current, page)
    projectPreview.show(layout, tab, () => {
      // The handoff ends on its own timer, with no section patch to observe, so
      // this is the ONE section signal that must force the whole sweep: the
      // overlay and the center's `inert` are derived from `previewTab`.
      if (!layout.isConnected) return
      const forced = new Event("workbench:section")
      forced.workbenchForce = true
      layout.dispatchEvent(forced)
    }, page)
    this.previewTab = projectPreview.sync(layout, this.currentTab, page)
    this.renderTabs()
    this.syncHistoryPanel()
  },

  click(event) {
    // A context-menu item is resolved BEFORE every other branch: its click must
    // never also reach the project shortcut / tab handling underneath it.
    const menuItem = event.target.closest?.("[data-workbench-project-menu-action]")
    if (menuItem) {
      if (!sameTabClick(event, menuItem)) return
      if (menuItem.matches(PROJECT_MENU_SETTINGS)) {
        // Leave the real anchor's action to the browser/LiveView.
        this.closeProjectMenu()
      } else if (menuItem.dataset.workbenchProjectMenuAction === "open") {
        event.preventDefault()
        event.stopPropagation()
        this.menuRow?.querySelector("a.workbench-project-link")?.click()
        this.closeProjectMenu()
      }
      return
    }
    if (event.target === this.pressedBackdrop) {
      const dialog = this.pressedBackdrop
      this.pressedBackdrop = null
      this.closeWindow(dialog)
      return
    }
    const trigger = event.target.closest("button, a")
    if (!trigger) return
    const overflowKey = trigger.dataset.workbenchTabOverflowKey
    const tabLink = trigger.matches("a.workbench-tab-link") || Boolean(overflowKey)
    const historyRow = trigger.matches("a[data-workbench-open]") && trigger.closest("[data-workbench-item]")
    if ((tabLink || historyRow) && sameTabClick(event, trigger)) {
      const href = trigger.getAttribute("href")
      const key = overflowKey || (historyRow ? historyKey(this.node, historyRow.dataset) :
        trigger.closest("[data-tab-key]")?.dataset.tabKey)
      if (overflowKey) trigger.closest("#workbench-tabs-overflow").open = false
      if (key && safeHref(href)) {
        if (key === this.currentTab && href === currentHref() && !navigation.moving) {
          if (tabLink) {
            event.preventDefault()
            event.stopPropagation()
            if (this.gitDiff) this.closeGitDiff()
            else if (overflowKey) this.focusTab(key)
          }
        } else {
          this.indicateActivation(href, key, tabLink && (event.detail === 0 || Boolean(overflowKey)),
            historyRow ? {row: historyRow, anchor: trigger} : null)
        }
      }
      return
    }
    if ("workbenchCloseGitDiff" in trigger.dataset) {
      this.closeGitDiff()
      return
    }
    if ("workbenchGitPreview" in trigger.dataset && !this.media.matches) {
      this.focusGitDiff = true
      this.setGit(false)
    }
    if (trigger.matches("a.workbench-project-link") && sameTabClick(event, trigger)) {
      const {workbenchNode, workbenchProject, workbenchProjectPoint} = trigger.dataset
      const href = currentHref()
      const onOverview = navigationHref(trigger.getAttribute("href")) === href
      const scoped = this.tabsForProject(workbenchNode, workbenchProjectPoint || workbenchProject, this.visibleProjectMapping())
      // A pinned Settings tab must not trap the shortcut in Settings or reopen
      // it when the row already shows its overview. Other tabs remain eligible.
      const tabs = location.pathname === PROJECT_SETTINGS_PATH || onOverview
        ? scoped.filter(tab => tab.kind !== "settings") : scoped
      const active = tabs.find(tab => tab.active) || tabs.at(-1)
      // A legacy conversation can be open without its server-side project.
      // Let an explicit project click open that project's home in this case.
      const alreadyHere = active && active.key === this.currentTab && active.href === href && !navigation.moving
      if (alreadyHere && !this.project) return
      const navigating = Boolean(this.previewTab)
      const canRestore = safeHref(active?.href)
      this.switchProject(canRestore ? active : undefined)
      if (canRestore || (onOverview && !navigation.moving)) {
        event.preventDefault()
        event.stopPropagation()
        if (canRestore && (!alreadyHere || navigating)) this.navigate(active.href, {key: active.key})
        else if (this.gitDiff) this.closeGitDiff()
        return
      }
    }
    const create = trigger.closest("#workbench-create")
    if (create) create.open = false
    if ("workbenchNewConversation" in trigger.dataset) {
      this.navigate(route("/assistant", this.node, {wb_project: this.project, wb_draft: id()}))
      return
    }
    if ("workbenchNewTask" in trigger.dataset && this.pageSnapshot().data.workbenchPage === "dashboard") {
      const prompt = this.pageRoot()?.querySelector("#prompt")
      if (prompt) {
        event.preventDefault()
        if (this.gitDiff) {
          event.stopPropagation()
          this.closeGitDiff(() => { if (prompt.isConnected) prompt.focus() })
        } else {
          prompt.focus()
        }
        return
      }
    }
    if (trigger.id === "workbench-git-toggle") this.setGit(!this.gitOpen, true)
    if (trigger.id === "workbench-history-toggle") {
      if (this.gitOpen) {
        this.setGit(false)
        this.setHistory(true, !this.media.matches)
      } else {
        this.setHistory(trigger.getAttribute("aria-expanded") !== "true", !this.media.matches)
      }
    }
    if (trigger.id === "workbench-history-overlay") {
      if (this.gitOpen) this.setGit(false, true)
      else this.setHistory(false, true)
    }
    if ("workbenchCloseHistory" in trigger.dataset) this.setHistory(false, true)
    if ("workbenchCloseGit" in trigger.dataset) this.setGit(false, true)
    if ("workbenchSettings" in trigger.dataset) this.openSettingsWindow(event, trigger)
    if (this.handleProjectWindow(event, trigger)) return
    if ("workbenchCloseWindow" in trigger.dataset) this.closeWindow(trigger.closest("dialog"))
    if ("workbenchCloseTab" in trigger.dataset) this.closeTab(trigger.dataset.workbenchCloseTab, event.detail === 0)
  },

  closeTab(key, restoreFocus) {
    // The store decides everything about a close, including where attention goes.
    const {tabs, closed, focus} = closeTabIn(this.tabs, key, this.visibleProjectMapping())
    if (!closed) return
    navigation.cancelPending(key)
    projectPreview.forget(closed)
    if (closed.kind === "draft") {
      const projects = this.el.querySelector("#workbench-projects")
      if (projects) this.pushEventTo(projects, "discard_assistant_draft", {id: closed.id})
    }
    this.tabs = tabs
    this.persistTabs()
    this.renderTabs()
    this.paintHistoryPending()

    if (key === this.currentTab) {
      const blank = closed.projectPath ? {wb_home: "1", project: closed.projectPath} : {wb_home: "1"}
      this.navigate(focus?.href || route("/projects", this.node, blank), {key: focus?.key || null, restoreFocus})
    } else if (restoreFocus) {
      this.focusTab(focus?.key)
    }
  },

  persistTabs() { write(sessionStorage, TAB_KEY, this.tabs) },

  focusTab(key) {
    const anchor = key && this.el.querySelector(`[data-tab-key="${CSS.escape(key)}"] .workbench-tab-link`)
    const control = anchor || this.el.querySelector("#workbench-create-toggle")
    control?.focus({preventScroll: true})
  },

  indicateActivation(href, key, restoreFocus, history) {
    const reopened = navigation.request(href, key, restoreFocus ? document.activeElement : null, repaintPending)
    this.paintHistoryPending()
    if (history) this.pendingHistory = {...history, activation: navigation.pending}
    this.paintPending()
    // A late arrival may already be on screen. A new explicit click can
    // reopen it even if LiveView emits no navigation for the current URL.
    if (reopened && href === currentHref()) {
      navigation.commit(href)
      this.onNavigation()
    }
  },

  settleActivation() {
    if (!this.routeConfirmed) return
    const done = navigation.confirm(currentHref(), this.currentTab ?? null)
    if (!done) return
    this.paintPending()
    if (!done.focus) return
    const revision = navigation.revision
    requestAnimationFrame(() => {
      const focused = document.activeElement
      if (mountedWorkbench === this && this.el.isConnected && navigation.revision === revision &&
          currentHref() === done.href && (this.currentTab ?? null) === done.key &&
          (focused === document.body || focused === done.focus)) this.focusTab(done.key)
    })
  },

  maybeOpenDefaultDraft(data = this.pageSnapshot().data) {
    if (!this.routeConfirmed || this.currentTab || this.previewTab || this.gitDiff) return
    const url = new URL(location.href)
    const href = defaultDraftHref(url, data, this.visibleTabs().length > 0)
    if (!href) return
    const scope = new URL(href, url.origin).searchParams.get("wb_project")
    if (this.tabsForProject(this.node, scope).length) return
    const source = exactHref(url)
    const revision = navigation.revision
    queueMicrotask(() => {
      // A newer patch, user navigation or browser traversal may have won.
      if (mountedWorkbench !== this || !this.el.isConnected || currentHref() !== source ||
          navigation.revision !== revision || this.pageSnapshot().data.workbenchDefaultDraft !== href ||
          this.railTabs().length || this.tabsForProject(this.node, scope).length ||
          !navigation.claimDefault(source, JSON.stringify([this.node, scope]))) return
      this.navigate(href)
    })
  },

  navigate(href, {key, restoreFocus} = {}) {
    if (!safeHref(href)) return
    if (key !== undefined) {
      if (!navigation.moving && currentHref() === href && (this.currentTab ?? null) === key) {
        if (this.gitDiff) this.closeGitDiff()
        else if (restoreFocus) this.focusTab(key)
        return
      }
      this.indicateActivation(href, key, restoreFocus)
    }
    const mode = navigationKind(currentHref(), href, this.pageSnapshot().data.workbenchPage)
    const anchor = link(href, "", "sr-only", mode)
    this.el.append(anchor)
    anchor.click()
    anchor.remove()
  },

}

export default Workbench

export const WorkbenchSection = {
  mounted() {
    this.layout = this.el.closest("#app-layout")
    this.notifyParent()
  },
  updated() { this.notifyParent() },
  destroyed() {
    // A conditional Git portal can vanish during a same-page patch without
    // updating another section. Reconcile the dock/diff after removal.
    if (this.el.id === "workbench-git-content" || this.el.id === "workbench-git-diff") {
      queueMicrotask(() => {
        if (this.layout?.isConnected) this.layout.dispatchEvent(new Event("workbench:section"))
      })
    }
  },
  notifyParent() {
    this.el.dispatchEvent(new CustomEvent("workbench:section", {bubbles: true}))
  },
}

export const WorkbenchWindow = {
  mounted() {
    this.settingsNavOpen = false
    this.narrow = matchMedia("(max-width: 767.98px)")
    this.syncPreferences()
    this.onSettingsNavigation = event => {
      if (!this.narrow.matches) return
      if (event.target.closest("#workbench-settings-nav-toggle")) {
        this.setSettingsNav(!this.settingsNavOpen)
      } else if (event.target.closest('#workbench-settings-nav [phx-click="select_category"]')) {
        this.setSettingsNav(false, true)
      }
    }
    this.el.addEventListener("click", this.onSettingsNavigation)
    this.onPreferenceChange = event => {
      const control = event.target
      if (control.dataset.workbenchPreference === "theme") {
        control.dataset.phxTheme = control.value
        control.dispatchEvent(new CustomEvent("phx:set-theme", {bubbles: true}))
      }
      if (control.dataset.workbenchPreference === "locale") {
        window.dispatchEvent(new CustomEvent("phx:set-locale", {detail: {locale: control.value}}))
      }
      if (control.dataset.workbenchPreference === "accent") {
        write(localStorage, ACCENT_KEY, control.value)
        applyAccent(this.el)
      }
    }
    this.onPreferenceStorage = () => this.syncPreferences()
    this.el.addEventListener("change", this.onPreferenceChange)
    window.addEventListener("storage", this.onPreferenceStorage)
    this.onSettingsEscape = event => {
      if (event.key !== "Escape" || event.defaultPrevented || document.querySelector("dialog[open]")) return
      if (this.narrow.matches && this.settingsNavOpen) {
        this.setSettingsNav(false, true)
        event.preventDefault()
      } else {
        forwardSettingsEscape()
      }
    }
    document.addEventListener("keydown", this.onSettingsEscape)
  },
  updated() {
    this.syncPreferences()
    this.setSettingsNav(this.settingsNavOpen)
  },
  setSettingsNav(open, focus = false) {
    this.settingsNavOpen = open
    this.el.toggleAttribute("data-settings-nav-open", open)
    const toggle = this.el.querySelector("#workbench-settings-nav-toggle")
    toggle?.setAttribute("aria-expanded", String(open))
    if (focus) toggle?.focus()
  },
  syncPreferences() {
    applyAccent(this.el)
    const theme = this.el.querySelector("#workbench-theme")
    const accent = this.el.querySelector("#workbench-accent")
    if (theme) theme.value = localStorage.getItem("phx:theme") || "system"
    if (accent) accent.value = read(localStorage, ACCENT_KEY, "")
  },
  destroyed() {
    this.el.removeEventListener("click", this.onSettingsNavigation)
    this.el.removeEventListener("change", this.onPreferenceChange)
    window.removeEventListener("storage", this.onPreferenceStorage)
    document.removeEventListener("keydown", this.onSettingsEscape)
  },
}
