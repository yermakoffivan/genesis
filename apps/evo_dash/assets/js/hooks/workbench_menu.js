// Pure decisions for the project shortcut context menu in `workbench.js`: where
// the menu lands and which item a key moves to. No DOM read, no globals, no
// timers — the hook owns the element, the geometry read and the focus call.

// Coerce one numeric input: a missing, non-numeric or infinite value is 0, so a
// menu opened from a partly measured trigger still lands somewhere sane.
function amount(value) {
  return Number.isFinite(value) ? value : 0
}

// One axis of `placeMenu`: flip the menu to the cursor's left/above when it
// would overflow that edge, then clamp it inside the viewport leaving `margin`.
function placeAxis(start, size, extent, margin) {
  const from = amount(start)
  const length = amount(size)
  const gap = amount(margin)
  // No viewport extent (an unmeasured document) means NO clamping at all: the
  // margin floor is the only bound, so a huge coordinate is never inverted.
  if (!Number.isFinite(extent)) return Math.max(gap, from)
  const flipped = from + length + gap > extent ? from - length : from
  const limit = extent - length - gap
  // The menu cannot fit between the margins: pin it to the margin instead of
  // returning an inverted clamp range.
  if (limit <= gap) return gap
  return Math.min(Math.max(flipped, gap), limit)
}

// The menu's top-left starts at the cursor and falls back inside the viewport.
export function placeMenu({x, y, width, height, viewport, margin = 8} = {}) {
  return {
    left: placeAxis(x, width, viewport?.width, margin),
    top: placeAxis(y, height, viewport?.height, margin),
  }
}

// Move one item with wrap-around. `-1` means "no items"; an index outside the
// list starts at the near end, so an unset index still lands on the first item
// for a forward move and on the last item for a backward one.
export function nextIndex(index, count, delta) {
  const size = Number.isFinite(count) ? Math.trunc(count) : 0
  if (size <= 0) return -1
  const step = Number.isFinite(delta) ? Math.trunc(delta) : 0
  const valid = Number.isInteger(index) && index >= 0 && index < size
  const from = valid ? index : (step < 0 ? 0 : -1)
  return (((from + step) % size) + size) % size
}

// The absolute jump keys. Home/End ignore the current item; every other key
// reports `-1` so the caller leaves the event alone.
export function itemIndexFor(key, count) {
  if (key !== "Home" && key !== "End") return -1
  const size = Number.isFinite(count) ? Math.trunc(count) : 0
  if (size <= 0) return -1
  return key === "Home" ? 0 : size - 1
}

// The identity a project row hands to the section menu. A row's workspace POINT
// is the identity and its project path is only the legacy alias, so a row that
// predates points resolves BOTH fields to the same value instead of leaving the
// settings push with an empty scope. `workbenchNode` is what the row link
// carries; the menu's own copy spells it `workbenchProjectNode`, so the same
// resolver round-trips either dataset.
export function menuTarget(data = {}) {
  const source = data || {}
  const project = source.workbenchProject || source.workbenchProjectPoint || ""
  return {
    workbenchProject: project,
    workbenchProjectPoint: source.workbenchProjectPoint || project,
    workbenchProjectName: source.workbenchProjectName || "",
    workbenchProjectNode: source.workbenchNode || source.workbenchProjectNode || "",
  }
}
