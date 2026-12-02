// Serialized into Chrome before the real app loads. Observe the DOM and
// Phoenix's own events; do not patch app code, storage, history, or timers.
function installWorkbenchObserver() {
  if (window !== window.top) return

  const ids = ["app-layout", "workbench-shell", "workbench-chrome", "sidebar", "workbench-page-host"]
  const recent = []
  let frame, previousPage, step, serial = 0

  function sameURL(actual, expected) {
    if (!actual || !expected) return false
    const a = new URL(actual, location.href), b = new URL(expected, location.href)
    a.searchParams.sort()
    b.searchParams.sort()
    return a.href === b.href
  }

  function link({selector, href, kind}) {
    return [...document.querySelectorAll(selector)].find(el =>
      sameURL(el.href, href) && (!kind || el.dataset.phxLink === kind))
  }

  function read() {
    const nodes = ids.map(id => document.getElementById(id))
    const [layout, shell, chrome, sidebar, host] = nodes
    const root = host?.querySelector(":scope > [data-phx-session][data-phx-main]")
    const marker = root?.querySelector("#workbench-page[data-workbench-page]")
    return {nodes, shell, root, marker,
      structured: Boolean(layout && host?.parentElement === layout && shell?.parentElement === layout &&
        shell.matches("[data-phx-session]") && chrome && shell.contains(chrome) && sidebar && chrome.contains(sidebar)),
      connected: Boolean(shell?.classList.contains("phx-connected") && root?.classList.contains("phx-connected"))}
  }

  function diagnostic(state = read()) {
    const want = step?.want
    return {
      href: location.href, title: document.title, socket: Boolean(window.liveSocket?.isConnected()),
      page: state.marker?.dataset.workbenchPage,
      pageProject: state.marker?.dataset.workbenchProject,
      root: state.root?.id, rootClass: state.root?.className, shellClass: state.shell?.className,
      missingFrameNodes: ids.filter((_, i) => !state.nodes[i]), structured: state.structured,
      contentReady: !want?.content || Boolean(state.marker?.querySelector(want.content)),
      requiredLinks: want?.links?.map(spec => ({...spec, found: Boolean(link(spec))})),
      sidebarProjectsLoading: document.querySelector("#sidebar #workbench-projects")
        ?.getAttribute("data-workbench-projects-loading") ?? null,
      sidebarWorkspaces: [...document.querySelectorAll("#sidebar a.workbench-project-link")].slice(0, 6)
        .map(el => ({href: el.getAttribute("href"), mode: el.dataset.phxLink, current: el.getAttribute("aria-current")})),
      events: recent.map(({serial: _, ...event}) => event),
    }
  }

  function update() {
    if (!step || step.done) return
    const {want, via, since} = step
    if (!sameURL(location.href, want.href)) return
    const state = read()
    if (!state.structured || !state.connected || state.marker?.dataset.workbenchPage !== want.page ||
        (want.project && state.marker.dataset.workbenchProject !== want.project) ||
        (want.content && !state.marker.querySelector(want.content)) || (want.links && !want.links.every(link))) return
    if (via) {
      const signals = recent.filter(entry => entry.serial > since && sameURL(entry.href, want.href))
      const pop = Boolean(via.direction)
      if (!signals.some(entry => entry.type === "phx:navigate" && entry.patch === via.retainPage &&
        entry.pop === pop && (!pop || entry.direction === via.direction))) return
      if (pop && !signals.some(entry => entry.type === "popstate" && entry.trusted)) return
      if (via.click) {
        if (!signals.some(entry => entry.type === "click" && entry.trusted && entry.actionTarget)) return
        if (!signals.some(entry => entry.type === "phx:page-loading-start" && entry.kind === via.click.kind)) return
      }
    }

    // Keep actual element references. Comparing ids would miss a Phoenix
    // remount that reconstructed the entire frame with identical markup.
    const initial = !frame
    if (initial) frame = state.nodes
    const result = {
      href: location.href, page: want.page, root: state.root.id, initial,
      replacedFrameNodes: ids.filter((_, i) => frame[i] !== state.nodes[i] || !frame[i].isConnected),
      samePageRoot: state.root === previousPage,
      oldPageRootConnected: previousPage?.isConnected,
    }
    previousPage = state.root
    step.finish({result})
  }

  function record(type, details) {
    recent.push({serial: ++serial, type, page: read().marker?.dataset.workbenchPage, ...details})
    if (recent.length > 24) recent.shift()
    // Evaluate on the real commit event as well as the post-morph DOM. A
    // Projects overview can immediately hand off to the Assistant; snapshot
    // its committed root before the driver ever receives a CDP response.
    update()
  }

  for (const type of ["phx:before-navigate", "phx:navigate", "phx:page-loading-start", "phx:page-loading-stop"]) {
    window.addEventListener(type, ({detail}) => {
      record(type, {href: detail?.href || detail?.to, kind: detail?.kind,
        patch: detail?.patch, pop: detail?.pop, direction: detail?.direction})
    }, true)
  }
  window.addEventListener("popstate", event => record("popstate", {href: location.href, trusted: event.isTrusted}), true)
  document.addEventListener("click", event => {
    const anchor = event.target.closest?.("a[href]")
    if (anchor) {
      const spec = step?.via?.click
      record("click", {href: anchor.href, kind: anchor.dataset.phxLink, trusted: event.isTrusted,
        actionTarget: Boolean(spec && anchor.matches(spec.selector) && anchor.dataset.phxLink === spec.kind)})
    }
  }, true)
  new MutationObserver(update).observe(document, {subtree: true, childList: true, attributes: true})

  window.__workbenchLifecycle = {
    diagnostic,
    arm(want, via, timeout) {
      if (step && !step.done) throw new Error("A workbench lifecycle assertion is already armed")
      if (via && !sameURL(location.href, via.from)) throw new Error(`Cannot leave ${location.href}; expected ${via.from}`)
      const current = step = {want, via, since: serial, done: false}
      current.promise = new Promise(resolve => {
        const deadline = setTimeout(() => current.finish({diagnostic: diagnostic()}), timeout)
        current.finish = result => {
          clearTimeout(deadline)
          current.done = true
          resolve(result)
        }
      })
      update()
    },
    wait() { return step.promise },
    point(spec, scroll) {
      const el = link(spec)
      if (!el) throw new Error(`Click target missing: ${JSON.stringify(spec)}`)
      if (scroll) el.scrollIntoView({block: "nearest", inline: "nearest", behavior: "instant"})
      const box = el.getBoundingClientRect()
      const x = box.left + box.width / 2, y = box.top + box.height / 2
      const hit = document.elementFromPoint(x, y)
      if (!box.width || !box.height || !el.contains(hit)) {
        throw new Error(`Cannot click ${el.href} at (${x}, ${y}); hit ${hit?.tagName || "outside viewport"} #${hit?.id || ""}`)
      }
      return {x, y}
    },
  }
}

module.exports = {installWorkbenchObserver}
