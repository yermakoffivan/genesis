const PAGE_HOST = "#workbench-page-host"
const PAGE_MARKER = "[data-workbench-page]"
const DETACHED_PAGE_MARKER = `#workbench-page${PAGE_MARKER}`

const PAGE_DATASET_KEYS = [
  "workbenchNode", "workbenchNodeName", "workbenchProject", "workbenchProjectPoint",
  "workbenchPage", "workbenchRoute", "workbenchTask", "workbenchSession", "workbenchTitle",
  "workbenchDraft", "workbenchDraftProject", "workbenchDefaultDraft",
  "workbenchGitBranch", "workbenchStartingCommit", "workbenchAccentDefault",
  "workbenchHistoryScopePending",
]
// Draft-only page fields: they describe the DRAFT of the current URL, never the
// dock's scope. `Overview.default_draft_path/1` (Elixir) returns nil as soon as
// the URL names a tab, so a tab switch rewrites all three without touching the
// node, project or Git scope — they stay in the page snapshot because the draft
// consumers (`maybeOpenDefaultDraft/1`, the rail's chat→draft alias) read them,
// but they are NEVER inputs of the dock's dirty signature.
const DRAFT_DATASET_KEYS = ["workbenchDraft", "workbenchDraftProject", "workbenchDefaultDraft"]

// The dock sweep's own signature inputs: every captured page field EXCEPT the
// draft-only ones, derived ONCE here instead of scattering conditionals through
// the probe. `workbenchPageInputs/1` keeps the full list for page identity.
export const DOCK_SIGNATURE_KEYS = PAGE_DATASET_KEYS.filter(key => !DRAFT_DATASET_KEYS.includes(key))

const SCOPE_KEY = "workbenchShellScope"
const PAGE_ATTRIBUTES = [...PAGE_DATASET_KEYS, SCOPE_KEY].map(key =>
  "data-" + key.replace(/[A-Z]/g, letter => "-" + letter.toLowerCase()))

const EMPTY_OK = new Set(["workbenchPage", "workbenchRoute"])

function pageInputs(keys, data = {}) {
  return keys.map(key => {
    // Distinguish a missing page or route guard from an explicitly empty value.
    const value = data[key]
    return value == null ? (EMPTY_OK.has(key) ? null : "") : String(value)
  })
}

export function workbenchPageInputs(data = {}) {
  return pageInputs(PAGE_DATASET_KEYS, data)
}

export function dockSignatureInputs(data = {}) {
  return pageInputs(DOCK_SIGNATURE_KEYS, data)
}

export function draftSignatureInputs(data = {}) {
  return pageInputs(DRAFT_DATASET_KEYS, data)
}

function findPage(layout, host) {
  return (host ? host.querySelector(DETACHED_PAGE_MARKER) : layout.querySelector(PAGE_MARKER)) ?? null
}

function findScroll(layout, host, element) {
  // An attached layout can render the metadata marker inside the scroller.
  return element?.querySelector("#main-scroll") ?? (host ? null : layout.querySelector("#main-scroll") ?? null)
}

function pageSnapshot(layout, host, element, scroll = findScroll(layout, host, element)) {
  const data = {...layout.dataset}
  // Page fields never inherit from chrome, including while the routed root is
  // being replaced. With no separate host, retain the attached-layout fallback.
  if (host || element) for (const key of PAGE_DATASET_KEYS) data[key] = element?.dataset[key]
  if (host) data.accentColor = element?.dataset.accentColor
  data[SCOPE_KEY] = element?.dataset[SCOPE_KEY]
  const signature = JSON.stringify(workbenchPageInputs(data))
  return {element, scroll, data, signature}
}

export function readWorkbenchPage(layout) {
  const host = layout.querySelector(PAGE_HOST)
  return pageSnapshot(layout, host, findPage(layout, host))
}

export function createWorkbenchPageBridge({layout, onChange, sendScope}) {
  // The host is part of the static frame; LiveView replaces its child root,
  // not the host itself. Don't process the independent shell's mutations.
  const host = layout.querySelector(PAGE_HOST)
  let destroyed = false
  let connected = true
  let currentPage
  let lastToken

  function applyPage(page) {
    if (destroyed) return
    currentPage = page
    // A token belongs to the page's connected render and its transport, not
    // the URL or the shell. An absent marker is not a new binding.
    const token = page.data[SCOPE_KEY]
    if (host && connected && page.element && token?.trim() && token !== lastToken) {
      lastToken = token
      sendScope(token)
    }
    onChange(page)
  }

  const observer = typeof MutationObserver === "function" ? new MutationObserver(records => {
    const element = findPage(layout, host)
    const scroll = findScroll(layout, host, element)
    const changed = element !== (currentPage?.element ?? null) || scroll !== (currentPage?.scroll ?? null) ||
      records.some(record => record.type === "attributes" && (record.attributeName === "inert"
        ? record.target === scroll
        : record.target === element || (!host && record.target === layout)))
    if (changed) applyPage(pageSnapshot(layout, host, element, scroll))
  }) : null
  // A routed morph may reset the applied accent or inert without changing
  // navigation metadata. Equality-guarded writes keep observer repair bounded.
  const attributeFilter = [...PAGE_ATTRIBUTES, "inert"]
  if (host) attributeFilter.push("data-accent-color")
  observer?.observe(host || layout, {subtree: true, childList: true, attributes: true, attributeFilter})

  function syncPage() {
    if (!destroyed) applyPage(readWorkbenchPage(layout))
  }

  return {
    syncPage,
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
      observer?.disconnect()
    },
  }
}
