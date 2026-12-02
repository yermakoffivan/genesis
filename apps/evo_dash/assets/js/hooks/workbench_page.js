const PAGE_HOST = "#workbench-page-host"
const PAGE_MARKER = "[data-workbench-page]"
const DETACHED_PAGE_MARKER = `#workbench-page${PAGE_MARKER}`
const PAGE_SLOT = "#workbench-page-slot"
const PAGE_GEOMETRY = ["x", "y", "width", "height"].map(key => `--workbench-page-${key}`)

const PAGE_DATASET_KEYS = [
  "workbenchNode", "workbenchNodeName", "workbenchProject", "workbenchProjectPoint",
  "workbenchPage", "workbenchRoute", "workbenchTask", "workbenchSession", "workbenchTitle",
  "workbenchDraft", "workbenchDraftProject", "workbenchDefaultDraft",
  "workbenchGitBranch", "workbenchStartingCommit", "workbenchAccentDefault",
  "workbenchHistoryScopePending",
]
const SCOPE_KEY = "workbenchShellScope"
const PAGE_ATTRIBUTES = [...PAGE_DATASET_KEYS, SCOPE_KEY].map(key =>
  "data-" + key.replace(/[A-Z]/g, letter => "-" + letter.toLowerCase()))

export function workbenchPageInputs(data) {
  return PAGE_DATASET_KEYS.map(key => {
    // Distinguish a missing page or route guard from an explicitly empty value.
    const value = data[key]
    return value == null ? (key === "workbenchPage" || key === "workbenchRoute" ? null : "") : String(value)
  })
}

function findPage(layout, host) {
  return (host ? host.querySelector(DETACHED_PAGE_MARKER) : layout.querySelector(PAGE_MARKER)) ?? null
}

function pageSnapshot(layout, host, element) {
  const data = {...layout.dataset}
  // Page fields never inherit from chrome, including while the routed root is
  // being replaced. With no separate host, retain the attached-layout fallback.
  if (host || element) for (const key of PAGE_DATASET_KEYS) data[key] = element?.dataset[key]
  if (host) data.accentColor = element?.dataset.accentColor
  data[SCOPE_KEY] = element?.dataset[SCOPE_KEY]
  const signature = JSON.stringify(workbenchPageInputs(data))
  return {element, data, signature}
}

export function readWorkbenchPage(layout) {
  const host = layout.querySelector(PAGE_HOST)
  return pageSnapshot(layout, host, findPage(layout, host))
}

export function observeWorkbenchPage(layout, currentPage, onChange) {
  if (typeof MutationObserver !== "function") return null
  // The host is part of the static frame; LiveView replaces its child root,
  // not the host itself. Don't process the independent shell's mutations.
  const host = layout.querySelector(PAGE_HOST)
  const observer = new MutationObserver(records => {
    const element = findPage(layout, host)
    const changed = element !== (currentPage() ?? null) || records.some(record =>
      record.type === "attributes" && (record.target === element || (!host && record.target === layout)))
    if (changed) onChange(pageSnapshot(layout, host, element))
  })
  // In the detached page a patch can reset the applied accent without
  // changing its default. Legacy hooks write the layout accent themselves.
  const attributeFilter = host ? [...PAGE_ATTRIBUTES, "data-accent-color"] : PAGE_ATTRIBUTES
  observer.observe(host || layout, {subtree: true, childList: true, attributes: true, attributeFilter})
  return observer
}

export function createWorkbenchPageBridge({layout, chrome, onChange, sendScope}) {
  const detached = !!layout.querySelector(PAGE_HOST)
  let destroyed = false
  let connected = true
  let pageElement = null
  let lastToken
  let slot = null
  let frame = null

  const pageObserver = observeWorkbenchPage(layout, () => pageElement, applyPage)
  const sizeObserver = detached && typeof ResizeObserver === "function" ? new ResizeObserver(scheduleGeometry) : null
  sizeObserver?.observe(layout, {box: "border-box"})

  function applyPage(page) {
    if (destroyed) return
    pageElement = page.element
    // A token belongs to the page's connected render and its transport, not
    // the URL or the shell. An absent marker is not a new binding.
    const token = page.data[SCOPE_KEY]
    if (detached && connected && pageElement && token?.trim() && token !== lastToken) {
      lastToken = token
      sendScope(token)
    }
    onChange(page)
  }

  function syncPage() {
    if (!destroyed) applyPage(readWorkbenchPage(layout))
  }

  function cancelGeometry() {
    if (frame === null) return
    cancelAnimationFrame(frame)
    frame = null
  }

  function scheduleGeometry() {
    if (destroyed || frame !== null) return
    if (typeof requestAnimationFrame !== "function") {
      syncGeometry()
      return
    }
    frame = requestAnimationFrame(() => {
      frame = null
      syncGeometry()
    })
  }

  function clearGeometry() {
    if ("workbenchPagePositioned" in layout.dataset) delete layout.dataset.workbenchPagePositioned
    for (const property of PAGE_GEOMETRY) {
      if (layout.style.getPropertyValue(property)) layout.style.removeProperty(property)
    }
  }

  function syncGeometry() {
    if (destroyed || !detached) return
    cancelGeometry()
    const nextSlot = chrome.querySelector(PAGE_SLOT)
    if (nextSlot !== slot) {
      if (slot) sizeObserver?.unobserve(slot)
      slot = nextSlot
      if (slot) sizeObserver?.observe(slot, {box: "border-box"})
    }
    if (!slot) {
      clearGeometry()
      return
    }

    const bounds = slot.getBoundingClientRect()
    const origin = layout.getBoundingClientRect()
    const values = [bounds.left - origin.left, bounds.top - origin.top, bounds.width, bounds.height]
    PAGE_GEOMETRY.forEach((property, index) => {
      const value = `${values[index]}px`
      if (layout.style.getPropertyValue(property) !== value) layout.style.setProperty(property, value)
    })
    if (layout.dataset.workbenchPagePositioned !== "true") layout.dataset.workbenchPagePositioned = "true"
  }

  return {
    syncPage,
    syncGeometry,
    disconnected() { connected = false },
    reconnected() {
      // Do not replay the old transport's token. The page may already have
      // rendered a new token while the shell was disconnected; read it now.
      connected = true
      syncPage()
    },
    destroy() {
      if (destroyed) return
      destroyed = true
      pageObserver?.disconnect()
      sizeObserver?.disconnect()
      cancelGeometry()
      if (detached) clearGeometry()
    },
  }
}
