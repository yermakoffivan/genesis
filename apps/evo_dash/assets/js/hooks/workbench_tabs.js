// The pure tab-store half of the workbench tab rail: the persisted open-tab
// list and every decision about it (restore, preview replacement, pin, close,
// eviction, cycling). The DOM half lives in workbench.js, which owns the
// storage, the anchor validator's origin and the rendering; everything between
// the markers below is total and side-effect free — no document, window,
// location, sessionStorage, clipboard or timers — so
// `workbench_tabs.test.cjs` can run THIS source through node:vm with `URL` as
// its only global (the workbench_panel.test.cjs convention).

// --- WorkbenchTabs: pure tab store
// One tab is a plain, string-valued record:
//   {key, kind, id, node, projectPath, project, title, location, href,
//    preview?, active?}
// `key` is `JSON.stringify([node, projectPath, kind, id])`, with an empty
// projectPath for tasks: their node + task id already identifies the view.
// projectPath still determines which rail shows the tab. The local task node
// is also empty, including for an explicit legacy `node=local` route.
const MAX_TABS_PER_PROJECT = 40
const TAB_GROUP_ORDER = ["project", "task", "chat", "diff", "other"]
const REVIEW_PATH = /^\/review\/([^/]+)(?:\/commit\/[^/]+)?$/
const PROJECT_SETTINGS_PATH = "/projects/settings"
// Only used to resolve a RELATIVE persisted href into `.pathname`/`.search`;
// the origin is never read back and never compared against a real page.
const TAB_BASE_URL = "https://workbench.invalid"

// Drafts, project forms, project settings, the unscoped assistant and Git diffs
// are ALWAYS pinned: a preview must never replace a place the user parked.
function alwaysPinned(kind) {
  return kind === "draft" || kind === "project" || kind === "settings" || kind === "assistant" || kind === "diff"
}

// One normalised string per field: `undefined`, `null` and a missing field all
// read the same, so no decision depends on how a record was produced.
function probe(value) {
  return value === undefined || value === null ? "" : String(value)
}

function safeList(value) {
  return Array.isArray(value) ? value : []
}

// A fresh, caller-owned array of fresh records: no exported function below ever
// mutates its input.
function copyList(tabs) {
  return safeList(tabs)
    .filter(entry => entry && typeof entry === "object")
    .map(entry => ({...entry}))
}

function nodeScope(node) {
  return node === "local" ? "" : probe(node)
}

function tabKey(node, projectPath, kind, id) {
  const type = probe(kind)
  if (type === "task") return JSON.stringify([nodeScope(node), "", type, probe(id)])
  if (type === "settings") return JSON.stringify([nodeScope(node), probe(projectPath), type, ""])
  return JSON.stringify([probe(node), probe(projectPath), type, probe(id)])
}

function tabGroup(kind) {
  switch (kind) {
    case "settings":
    case "project": return "project"
    case "task": return "task"
    case "assistant":
    case "draft":
    case "chat": return "chat"
    case "diff": return "diff"
    default: return "other"
  }
}

function sameScope(left, right) {
  return nodeScope(left?.node) === nodeScope(right?.node) &&
    probe(left?.projectPath) === probe(right?.projectPath)
}

// Persisted hrefs are untrusted; only same-origin relative paths are accepted.
function tabURL(value, origin = TAB_BASE_URL) {
  if (typeof value !== "string" || !value.startsWith("/") || value.startsWith("//")) return null
  try {
    const base = new URL(origin)
    const url = new URL(value, base)
    return url.origin === base.origin ? url : null
  } catch {
    return null
  }
}

function taskRoute(url) {
  if (!url) return null
  let id
  // The global Agents inspector is not a tab; only its task-focused route
  // aliases the live task and review destinations.
  if (url.pathname === "/tasks" || url.pathname === "/agents") {
    id = url.searchParams.get("task")
  } else {
    const match = REVIEW_PATH.exec(url.pathname)
    if (!match) return null
    try {
      id = decodeURIComponent(match[1])
    } catch {
      return null
    }
  }
  return id ? {kind: "task", id, node: nodeScope(url.searchParams.get("node"))} : null
}

// Keep points opaque (including their spelling); a checkout path is never a
// settings identity. Both registry namespaces have named project points.
function isProjectPoint(value) {
  return typeof value === "string" && /^vct:\/\/\/(?:projects|workspaces)\//.test(value) &&
    value.slice("vct:///".length).split("/").every(part => part.trim() && part !== "." && part !== ".." &&
      !/[\x00-\x1f\x7f]/.test(part))
}

// URLSearchParams silently repairs malformed encodings and takes the first
// duplicate; neither is safe for the identity of a project-owned tab.
function settingsRoute(url) {
  if (url?.pathname !== PROJECT_SETTINGS_PATH) return null
  const identity = new Map()
  try {
    for (const pair of url.search.slice(1).replace(/\+/g, " ").split("&")) {
      const [name, ...value] = pair.split("=")
      const key = decodeURIComponent(name)
      if (/^(project|node)\[/.test(key)) return null
      if (key !== "project" && key !== "node") continue
      const decoded = decodeURIComponent(value.join("="))
      if (identity.has(key) || !decoded.trim() || /[\x00-\x1f\x7f]/.test(decoded)) return null
      identity.set(key, decoded)
    }
  } catch {
    return null
  }
  const projectPath = identity.get("project")
  if (!isProjectPoint(projectPath)) return null
  return {kind: "settings", id: "", node: nodeScope(identity.get("node")), projectPath}
}

function safeHref(value, origin) {
  const url = tabURL(value, origin || TAB_BASE_URL)
  return !!url && (/^\/(projects|tasks|assistant)$/.test(url.pathname) || !!taskRoute(url) || !!settingsRoute(url))
}

function projectTabs(tabs, node, projectPath) {
  const scoped = {node, projectPath}
  return safeList(tabs).filter(tab => tab && sameScope(tab, scoped))
}

// This optional mapping is for display only; preview reuse, activation and
// eviction still operate on each tab's own exact storage scope.
function tabsForProject(tabs, node, projectPath, mapping) {
  const {point, path} = mapping || {}
  const scopeNode = nodeScope(node)
  const pairs = point && path && scopeNode === nodeScope(mapping.node) && (projectPath === point || projectPath === path)
  const scoped = pairs ? safeList(tabs).filter(tab => tab && nodeScope(tab.node) === scopeNode &&
    (tab.projectPath === point || (tab.projectPath === path && tab.kind !== "settings")))
    : projectTabs(tabs, node, projectPath)
  return scoped.sort((left, right) =>
    TAB_GROUP_ORDER.indexOf(tabGroup(left.kind)) - TAB_GROUP_ORDER.indexOf(tabGroup(right.kind)))
}

// Restore the persisted list. `raw` is whatever `JSON.parse` produced — a list,
// a JSON string, or garbage — and `validate(href)` decides whether a persisted
// href may be followed (the hook passes `safeHref` bound to its own origin).
// Every entry is re-normalised from its OWN href, then RE-KEYED from its fields
// so a stale or hand-edited key can never address the wrong tab. Duplicates
// keep the last route, but a late task alias must not lose an earlier scope or
// turn a pinned tab back into a preview.
function restore(raw, validate) {
  let list = raw
  if (typeof list === "string") {
    try {
      list = JSON.parse(list)
    } catch {
      return []
    }
  }
  const accept = typeof validate === "function" ? validate : safeHref
  const restored = new Map()
  for (const entry of safeList(list)) {
    const tab = normaliseStored(entry, accept)
    if (!tab) continue
    const previous = restored.get(tab.key)
    restored.set(tab.key, previous && tab.kind === "task" ? mergeTask(previous, tab) : tab)
  }
  return [...restored.values()]
}

function normaliseStored(entry, accept) {
  if (!entry || typeof entry !== "object") return null
  const url = tabURL(entry.href)
  if (!url || !accept(entry.href)) return null

  const route = taskRoute(url) || settingsRoute(url)
  const kind = route?.kind || probe(entry.kind)
  if (!kind || (!route && (kind === "task" || kind === "settings" || url.pathname === PROJECT_SETTINGS_PATH))) return null
  // `wb_workspace` used to scope a project view. Leave exact task and settings routes alone.
  const legacy = !route && url.searchParams.has("wb_workspace")
  if (legacy) url.searchParams.delete("wb_workspace")
  const tab = {
    kind,
    id: route?.id ?? probe(entry.id),
    node: route?.node ?? (url.searchParams.get("node") || ""),
    projectPath: route?.projectPath ?? (typeof entry.projectPath === "string" ? entry.projectPath : ""),
    project: probe(entry.project),
    title: probe(entry.title),
    location: probe(entry.location),
    href: legacy ? url.pathname + url.search + url.hash : entry.href,
    preview: entry.preview === true,
    active: entry.active === true,
  }
  if (kind === "project") {
    // A project tab is ONE project's task form: it carries no id and its scope
    // lives in the href itself, so a stored projectPath is not trusted.
    if (url.searchParams.get("wb_task") !== "1") return null
    const project = url.searchParams.get("project")
    if (!project) return null
    tab.id = ""
    tab.projectPath = project
    if (legacy) tab.title = tab.project || tab.title
  } else if (kind === "draft") {
    // A draft belongs to the project it was started FROM, which the href knows.
    tab.projectPath = url.searchParams.get("wb_project") || ""
  }
  tab.key = tabKey(tab.node, tab.projectPath, tab.kind, tab.id)
  if (alwaysPinned(tab.kind)) tab.preview = false
  return tab
}

function mergeTask(previous, next) {
  const scope = next.projectPath ? next : previous
  return {
    ...previous,
    ...next,
    projectPath: scope.projectPath,
    project: scope.project || (sameScope(previous, next) ? previous.project : ""),
    title: next.title || previous.title,
    location: next.location || previous.location,
    preview: previous.preview === true && next.preview === true,
  }
}

// Mark ONE tab active within its own project (the rail's "current" marker is
// derived per page, so the store only remembers where a project was left).
function markActive(list, key) {
  const target = list.find(entry => entry?.key === key)
  if (!target) return list
  for (const entry of list) if (sameScope(entry, target)) delete entry.active
  target.active = true
  return list
}

function activate(tabs, key) {
  return markActive(copyList(tabs), key)
}

// Trim ONE project down to MAX_TABS_PER_PROJECT. The eviction order IS the
// contract:
//   1. the project's OLDEST preview tab — the reuse slot is disposable, a
//      pinned tab is a deliberate choice;
//   2. else the OLDEST tab that is neither the ACTIVE tab nor a `draft`;
//   3. else the OLDEST tab that is not the ACTIVE tab (a draft, when there is
//      nothing else left to give);
//   4. else nothing: the ACTIVE tab is never evicted, so a project holding
//      nothing but its active tab stays over the cap.
function trimProject(list, scope) {
  let trimmed = list
  while (true) {
    const mine = projectTabs(trimmed, scope.node, scope.projectPath)
    if (mine.length <= MAX_TABS_PER_PROJECT) return trimmed
    const victim = evictionVictim(mine)
    if (!victim) return trimmed
    trimmed = trimmed.filter(entry => entry !== victim)
  }
}

function evictionVictim(projectTabs) {
  const disposable = projectTabs.filter(tab => tab.active !== true)
  if (!disposable.length) return null
  return disposable.find(tab => tab.preview === true) ||
    disposable.find(tab => tab.kind !== "draft") ||
    disposable[0]
}

// Open (or re-open) one tab; returns a NEW list, never mutating the input.
//
// `options.preview` marks a tab a LATER preview may replace in place (the hook
// passes it for `task`/`chat`); the always-pinned kinds ignore it. The order of
// decisions is the VS Code model:
//   1. an already-open KEY is UPDATED in place and selected — never duplicated
//      and never re-flagged, so pinning survives every later navigation;
//   2. the same HREF under another key is the same view: select that one
//      instead of adding a twin;
//   3. a new PREVIEW replaces the project's existing preview AT ITS POSITION,
//      so the reuse slot never walks along the strip; anything else APPENDS;
//   4. the project is trimmed to MAX_TABS_PER_PROJECT.
function openTab(tabs, tab, options) {
  const list = copyList(tabs)
  if (!tab || typeof tab !== "object") return list
  const next = scopedTab(tab, options)
  if (!next?.key || !next.kind) return list

  const index = list.findIndex(entry => entry.key === next.key)
  if (index >= 0) {
    const previous = list[index]
    const update = {...next, preview: !alwaysPinned(next.kind) && previous.preview === true}
    const merged = next.kind === "task" ? mergeTask(previous, update) : {...previous, ...update}
    list[index] = merged
    // A preview can learn its project after opening. Holding onto its key must
    // not leave two disposable views in the destination project.
    const scoped = merged.preview && !sameScope(previous, merged)
      ? list.filter(entry => entry === merged || !isPreviewFor(entry, merged))
      : list
    return trimProject(markActive(scoped, merged.key), merged)
  }

  const twin = list.findIndex(entry =>
    entry.kind === next.kind && entry.href === next.href && sameScope(entry, next))
  if (twin >= 0) {
    const previous = list[twin]
    const key = next.kind === "settings" ? next.key : previous.key
    list[twin] = {...previous, ...next, key, preview: !alwaysPinned(next.kind) && previous.preview === true}
    return markActive(list, key)
  }

  if (next.preview) {
    const slot = list.findIndex(entry => isPreviewFor(entry, next))
    if (slot >= 0) {
      list[slot] = next
      markActive(list, next.key)
      return trimProject(list, next)
    }
  }

  list.push(next)
  markActive(list, next.key)
  return trimProject(list, next)
}

function isPreviewFor(entry, scope) {
  return entry.preview === true && !alwaysPinned(entry.kind) && sameScope(entry, scope)
}

function scopedTab(tab, options) {
  const url = tabURL(tab.href)
  const route = taskRoute(url) || settingsRoute(url)
  const kind = route?.kind || probe(tab.kind)
  if (!route && (kind === "task" || kind === "settings" || url?.pathname === PROJECT_SETTINGS_PATH)) return null
  const projectPath = route?.projectPath ?? probe(tab.projectPath)
  return {
    ...tab,
    key: route ? tabKey(route.node, projectPath, kind, route.id)
      : probe(tab.key) || tabKey(tab.node, projectPath, kind, tab.id),
    kind,
    id: route?.id ?? probe(tab.id),
    node: route?.node ?? probe(tab.node),
    projectPath,
    project: probe(tab.project),
    title: probe(tab.title),
    location: probe(tab.location),
    href: probe(tab.href),
    preview: options?.preview === true && !alwaysPinned(kind),
  }
}

// Pinning is ONE-WAY: a pinned tab loses its preview flag and is then never a
// replacement target again. Nothing unpins a tab — closing it is the way back.
function pinTab(tabs, key) {
  const list = copyList(tabs)
  const tab = list.find(entry => entry.key === key)
  if (!tab || tab.preview !== true) return list
  tab.preview = false
  return list
}

// Close ONE tab and say where the user's attention goes next: the RIGHT
// neighbour in the same project, else the LEFT one, else `null` (the caller
// falls back to the project home). Closing is a view operation only — it never
// cancels the task or ends the session behind the tab.
function closeTab(tabs, key, mapping) {
  const list = copyList(tabs)
  const index = list.findIndex(entry => entry.key === key)
  if (index < 0) return {tabs: list, closed: null, focus: null}
  const closed = list[index]
  const siblings = tabsForProject(list, closed.node, closed.projectPath, mapping)
  const position = siblings.findIndex(entry => entry.key === key)
  return {tabs: list.filter((_, at) => at !== index), closed, focus: siblings[position + 1] || siblings[position - 1] || null}
}

// Alt+Arrow cycles the displayed rail in order and wraps. `direction` is 1
// for next and -1 for previous; an empty rail yields `null`.
function cycleTab(tabs, node, projectPath, currentKey, direction, mapping) {
  const mine = tabsForProject(tabs, node, projectPath, mapping)
  if (!mine.length) return null
  const step = direction < 0 ? -1 : 1
  const index = mine.findIndex(tab => tab.key === currentKey)
  if (index < 0) return step > 0 ? mine[0] : mine[mine.length - 1]
  return mine[(index + step + mine.length) % mine.length]
}
// WorkbenchTabs hook: workbench.js owns the DOM, the storage and the validator
// binding; the functions above own every tab decision.

export {MAX_TABS_PER_PROJECT, TAB_BASE_URL, PROJECT_SETTINGS_PATH, alwaysPinned, sameScope, tabKey,
  tabGroup, tabsForProject, isProjectPoint, safeHref, settingsRoute, restore, openTab, pinTab, closeTab, cycleTab, activate}
