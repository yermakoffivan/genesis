// The handoff spans adjacent LiveView shells in this document, not projects or
// browser history entries. It contains only a dock node and a scroll offset.
let handoff

const rowsSelector = "#workbench-history-rows"
const filtersSelector = "#workbench-history-filters"
const scrollKeys = new Set(["ArrowDown", "ArrowUp", "PageDown", "PageUp", "Home", "End", " "])

const viewKey = (el, node, project) => {
  const form = el.querySelector(filtersSelector)
  if (!form) return null
  const kind = form.querySelector("[data-history-kind]")?.dataset.historyKind
  if (!kind) return null
  return JSON.stringify([node, project, kind, form.elements.project.value,
    form.elements.status.value, form.elements.query.value])
}

export function createHistoryScroll(el, entry) {
  let scroller, track
  let waiting = Boolean(entry?.top)

  const onScroll = ({target}) => {
    if (!track || target !== scroller) return
    const top = Math.max(0, scroller.scrollTop)
    if (waiting && !top) return // e.g. a browser clamp while resetting the list
    waiting = false
    entry.top = top
  }
  const onInput = ({target, type, key}) => {
    if (type === "input" || type === "change" || type === "submit" || type === "click") {
      const kindChange = type === "click" && target.closest('[data-workbench-kind][aria-pressed="false"]')
      if (entry && target.closest(filtersSelector) && (kindChange || (type !== "click" &&
          viewKey(el, entry.node, entry.project) !== entry.key))) {
        waiting = track = false
        entry.top = 0
      }
    } else if (waiting && scroller && target.closest(rowsSelector) === scroller) {
      if (type === "pointerdown" && target !== scroller) return // links and Load more are not scrollbar input
      if (type === "keydown" && (!scrollKeys.has(key) || (key === " " && target.closest("button, a")))) return
      // Yield even at scrollTop=0 (wheel, touch, scrollbar or keyboard intent).
      waiting = false
      entry.top = Math.max(0, scroller.scrollTop)
    }
  }
  const inputEvents = ["input", "change", "submit", "click", "wheel", "touchmove", "pointerdown", "keydown"]
  el.addEventListener("scroll", onScroll, true)
  for (const type of inputEvents) el.addEventListener(type, onInput, true)

  return {
    sync({node, project, pending, visible}) {
      track = false
      if (pending) {
        if (entry?.node !== node) entry = null
        waiting = Boolean(entry?.top)
        scroller = null
        return
      }
      const rows = project && el.querySelector(rowsSelector)
      const key = rows && viewKey(el, node, project)
      if (!key) {
        entry = scroller = null
        waiting = false
        return
      }
      if (entry?.key !== key) {
        if (entry) rows.scrollTop = 0
        entry = {node, project, key, top: 0}
        waiting = false
      } else if (scroller !== rows || rows.dataset.loading === "true") {
        waiting = Boolean(entry.top)
      }
      scroller = rows
      track = visible && rows.dataset.loading !== "true"
      if (!track || !waiting || !rows.clientHeight) return
      const max = Math.max(0, rows.scrollHeight - rows.clientHeight)
      // Do not clamp to the current page's bottom while older pages remain.
      // Normal server-owned paging can make the offset reachable later.
      if (max < entry.top && rows.querySelector("[data-workbench-more]")) return
      rows.scrollTop = Math.min(max, entry.top)
      entry.top = rows.scrollTop
      waiting = false
    },
    snapshot() {
      // A scroll may have changed position just before teardown, without its
      // scroll event being delivered. Detached elements can no longer tell us.
      if (track && !waiting && scroller.isConnected) onScroll({target: scroller})
      return entry?.top ? {...entry} : null
    },
    destroy() {
      el.removeEventListener("scroll", onScroll, true)
      for (const type of inputEvents) el.removeEventListener(type, onInput, true)
    },
  }
}

export const historyMethods = {
  mountHistory(outgoing) {
    const previous = outgoing?.historyTransfer() || handoff
    this.historyDockNode = previous?.dockNode ?? null
    this.historyScroll = createHistoryScroll(this.el, previous?.scroll)
    handoff = null
  },

  historyTransfer() {
    return {dockNode: this.historyDockNode, scroll: this.historyScroll.snapshot()}
  },

  destroyHistory(ownsShell) {
    if (ownsShell) handoff = this.historyTransfer()
    this.historyScroll.destroy()
  },

  historyScopePending(page = this.pageRoot()) {
    return page?.dataset.workbenchHistoryScopePending === "true"
  },

  // The one repair the cheap sync path owns: both asides are server-rendered
  // `hidden` + `data-panel-state="closed"`, so a chrome patch can collapse a dock
  // the hook holds open. Property reads only — never geometry, never the sweep.
  // Over-detecting only spends one idempotent re-assert, so the availability
  // rules stay in `syncHistoryPanel/2` alone.
  panelMarkupReset() {
    const open = (selector, want) => {
      const panel = want && this.el.querySelector(selector)
      return Boolean(panel && (panel.hidden || panel.dataset.panelState !== "open"))
    }
    return open("#workbench-history", this.historyOpen) ||
      open("#workbench-git", this.gitOpen && Boolean(this.project))
  },

  syncHistoryScroll() {
    const panel = this.el.querySelector("#workbench-history")
    this.historyScroll.sync({node: this.node || "", project: this.project,
      pending: this.historyScopePending(), visible: panel?.dataset.panelState === "open" && !panel.inert})
  },

  // `scopeChanged` is the DOCK scope probe (`dockScopeSignature/1` in
  // `workbench.js`): only a change of node, project, History pending flag or Git
  // refresh scope may re-decide the dock. A tab switch, a new title or a draft
  // repaint keeps the applied state — the same open flags, the same reserved
  // width and the same content — and only re-asserts it through the panel host.
  syncHistoryPanel(animate = true, {scopeChanged = true} = {}) {
    const layout = this.layoutRoot()
    const panel = this.el.querySelector("#workbench-history")
    if (!panel) {
      this.historyDockNode = null
      this.setHistoryDrawer(false)
      this.syncHistoryScroll()
      this.syncPreviewPosition()
      return
    }
    const node = this.node || ""
    const pending = this.historyScopePending()
    const wide = this.media.matches
    const git = this.el.querySelector("#workbench-git")
    // A drawer dismissed while scope is unknown must not return on settlement.
    if (scopeChanged && pending && !wide) this.historyOpen = this.gitOpen = false
    const reserved = pending && wide && this.historyDockNode === node
    // Availability is the dock's SCOPE (the project path), never a draft field.
    const available = !pending && Boolean(this.project)
    const gitOpen = Boolean(git && this.gitOpen && available && (layout === this.el || this.gitContent()))
    const open = this.historyOpen && !gitOpen && (available || reserved)
    this.historyDockNode = open && wide ? node : null

    const toggle = this.el.querySelector("#workbench-history-toggle")
    const gitToggle = this.el.querySelector("#workbench-git-toggle")
    const resizer = this.el.querySelector("#workbench-right-resize")
    const drawerOpen = (open || gitOpen) && !wide
    const hideResizer = drawerOpen || !(open || gitOpen)
    // Capture focus and the separator's owner before making either panel inert.
    const active = document.activeElement
    const gitFocusLost = !gitOpen && git?.contains(active)
    const resizeFocusLost = resizer && active === resizer && (hideResizer || pending)
    const historyFocusLost = (!open || pending) && (panel.contains(active) || (pending && toggle && active === toggle))
    const returnToggle = gitFocusLost || (resizeFocusLost && git?.dataset.panelState === "open") ? gitToggle : toggle

    // Reuse the regular open geometry (including the separator) but never
    // keep outgoing History content visible or interactive under an unknown scope.
    const content = this.el.querySelector("#workbench-history-content")
    const visibility = available ? "" : "hidden"
    if (content && content.style.visibility !== visibility) content.style.visibility = visibility
    panel.inert = !open || pending || Boolean(this.previewTab)
    this.panelHost.apply(panel, open, animate)
    if (git) {
      git.inert = !gitOpen || Boolean(this.previewTab)
      this.panelHost.apply(git, gitOpen, animate)
    }
    if (resizer) {
      resizer.hidden = hideResizer
      resizer.inert = pending
    }
    const overlay = this.el.querySelector("#workbench-history-overlay")
    if (overlay) overlay.hidden = !drawerOpen
    const center = this.el.querySelector(".workbench-center")
    if (center) center.inert = drawerOpen || Boolean(this.previewTab)
    this.setHistoryDrawer(drawerOpen)
    if (toggle) {
      toggle.inert = pending
      toggle.setAttribute("aria-expanded", String(open && available))
    }
    gitToggle?.setAttribute("aria-expanded", String(gitOpen))
    if ((gitFocusLost || historyFocusLost || resizeFocusLost) && !center?.inert) {
      this.focusAfterRightDrawer((available && returnToggle) || this.el.querySelector("#workbench-create-toggle"))
    }
    this.syncHistoryScroll()
    this.syncPreviewPosition()
  },

  focusAfterRightDrawer(control) {
    const layout = this.layoutRoot()
    if (layout.hasAttribute("data-workbench-history-drawer-open")) return
    const target = layout.hasAttribute("data-workbench-sidebar-drawer-open")
      ? this.el.querySelector("#sidebar-mobile-close") : control
    target?.focus({preventScroll: true})
  },

  setHistoryDrawer(open, scroll) {
    const layout = this.layoutRoot()
    const attribute = "data-workbench-history-drawer-open"
    const changed = open !== layout.hasAttribute(attribute)
    if (changed) layout.toggleAttribute(attribute, open)
    this.syncPageInert(scroll)
    if (changed) layout.dispatchEvent(new Event("workbench:history-drawer"))
  },
}
