const PAGE_MARKER = "[data-workbench-page]"

const PAGE_DATASET_KEYS = [
  "workbenchNode", "workbenchNodeName", "workbenchProject", "workbenchProjectPoint",
  "workbenchPage", "workbenchRoute", "workbenchTask", "workbenchSession", "workbenchTitle",
  "workbenchDraft", "workbenchDraftProject", "workbenchDefaultDraft",
  "workbenchGitBranch", "workbenchStartingCommit",
]

const PAGE_ATTRIBUTES = PAGE_DATASET_KEYS.map(key =>
  "data-" + key.replace(/[A-Z]/g, letter => "-" + letter.toLowerCase()))

export function workbenchPageInputs(data) {
  return PAGE_DATASET_KEYS.map(key => {
    // Optional route guards distinguish missing (unguarded) from empty (invalid).
    const value = data[key]
    return value == null ? (key === "workbenchRoute" ? null : "") : String(value)
  })
}

export function readWorkbenchPage(layout) {
  const element = layout.querySelector(PAGE_MARKER)
  const data = {...layout.dataset}
  // An independent page owns the whole page snapshot: an omitted task, draft,
  // etc. must not leak from the previous route. Shell labels and controls still
  // come from the layout. Without a page marker the legacy layout is the source.
  if (element) for (const key of PAGE_DATASET_KEYS) data[key] = element.dataset[key]
  const signature = JSON.stringify(workbenchPageInputs(data))
  return {element, data, signature}
}

export function observeWorkbenchPage(layout, currentPage, onChange) {
  if (typeof MutationObserver !== "function") return null
  const observer = new MutationObserver(records => {
    const page = currentPage()
    // Section hooks notify for their own patches, but a removal (or a newly
    // inserted marker) can happen without a root or page hook update.
    const relevant = records.some(record => {
      if (record.type === "attributes") {
        return record.target === page || record.target === layout || record.attributeName === "data-workbench-page"
      }
      return Array.from(record.removedNodes).some(node => page && (node === page || node.contains(page))) ||
        Array.from(record.addedNodes).some(node => node.matches?.(PAGE_MARKER) || node.querySelector?.(PAGE_MARKER))
    })
    if (relevant) onChange(readWorkbenchPage(layout))
  })
  observer.observe(layout, {subtree: true, childList: true, attributeFilter: PAGE_ATTRIBUTES})
  return observer
}
