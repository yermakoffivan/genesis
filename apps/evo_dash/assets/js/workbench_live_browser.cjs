// Opt in against an ALREADY RUNNING dashboard (built workbench assets required):
//   WORKBENCH_BASE_URL=http://127.0.0.1:4000 \
//   WORKBENCH_PROJECT_POINT=vct:///workspaces/existing \
//   node apps/evo_dash/assets/js/workbench_live_browser.cjs
// WORKBENCH_PROJECT_POINT must name an existing local workspace with a usable member repo
// visible in the settled Recent Projects sidebar (the first five workspaces).
// Only navigates: no service is started, no fixtures are provisioned, and no forms are submitted.
// Node.js 20+ and Chrome; CHROME_BIN is optional. Use CHROME_NO_SANDBOX=1 only in
// an already-isolated environment where Chrome's sandbox cannot start.
const assert = require("node:assert/strict")
const {withChrome} = require("./workbench_chrome.cjs")
const {installWorkbenchObserver} = require("./workbench_lifecycle_observer.cjs")

const TIMEOUT = 20_000
// The sidebar can render a provisional current row before the registry resolves.
const SETTLED_PROJECT_ROW = '#sidebar #workbench-projects[data-workbench-projects-loading="false"] [data-workbench-project-row]'
const PROJECT_ROW = `${SETTLED_PROJECT_ROW} a.workbench-project-link`
const PROJECT_EDIT = `${SETTLED_PROJECT_ROW} a.workbench-project-edit`
const SETTINGS_TAB = "#workbench-tabs a.workbench-tab-link[aria-current=page]"

async function withPage(cdp, name, run) {
  const {browserContextId} = await cdp.send("Target.createBrowserContext")
  const messages = []
  let send, evaluate, unsubscribe, failed, stage = "launch tab"
  try {
    const {targetId} = await cdp.send("Target.createTarget", {url: "about:blank", browserContextId})
    const {sessionId} = await cdp.send("Target.attachToTarget", {targetId, flatten: true})
    send = (method, params, timeout) => cdp.send(method, params, sessionId, timeout)
    evaluate = async (expression, timeout) => {
      const {result, exceptionDetails} = await send("Runtime.evaluate", {
        expression, awaitPromise: true, returnByValue: true,
      }, timeout)
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description || exceptionDetails.text)
      return result.value
    }
    const call = (method, ...args) => evaluate(
      `window.__workbenchLifecycle.${method}(${args.map(arg => JSON.stringify(arg)).join(",")})`, TIMEOUT + 3000)
    const loaded = new Set()
    let onLoaded
    unsubscribe = cdp.subscribe(({method, params, sessionId: eventSession}) => {
      if (eventSession !== sessionId) return
      if (method === "Page.lifecycleEvent" && params.name === "DOMContentLoaded") {
        const key = `${params.frameId}/${params.loaderId}`
        loaded.add(key)
        onLoaded?.(key)
      }
      let message
      if (method === "Page.frameNavigated" && !params.frame.parentId) message = `document: ${params.frame.url}`
      if (method === "Network.responseReceived" && (params.type === "Document" || params.response.status >= 400)) {
        message = `HTTP ${params.response.status}: ${params.response.url}`
      }
      if (method === "Network.loadingFailed") message = `${params.type} request failed: ${params.errorText}`
      if (method === "Runtime.exceptionThrown") {
        message = params.exceptionDetails.exception?.description || params.exceptionDetails.text
      }
      if (method === "Log.entryAdded" && params.entry.level === "error") message = params.entry.text
      if (message) {
        messages.push(message.slice(0, 1000))
        if (messages.length > 12) messages.shift()
      }
    })
    await Promise.all(["Page", "Runtime", "Network", "Log"].map(domain => send(`${domain}.enable`)))
    await send("Page.setLifecycleEventsEnabled", {enabled: true})
    await send("Page.addScriptToEvaluateOnNewDocument", {source: `(${installWorkbenchObserver})()`})

    async function expect(want, via, act) {
      await call("arm", want, via || null, TIMEOUT)
      if (act) await act()
      const observation = await call("wait")
      if (observation.diagnostic) {
        throw new Error(`No committed ${want.page} at ${want.href} after ${TIMEOUT} ms.\nObservation: ${JSON.stringify(observation.diagnostic, null, 2)}`)
      }
      const result = observation.result
      assert.equal(result.initial, !via, "Expected the same document/observer throughout LiveView navigation")
      assert.deepEqual(result.replacedFrameNodes, [], "LiveView replaced frame nodes")
      if (via) {
        assert.equal(result.samePageRoot, via.retainPage,
          `Expected the routed LiveView root to be ${via.retainPage ? "retained" : "replaced"}; reached ${result.root}`)
        assert.equal(result.oldPageRootConnected, via.retainPage,
          "The outgoing LiveView root must be disconnected on cross-root navigation")
      }
    }

    await run({
      async direct(want) {
        stage = `direct load ${want.href}`
        const {frameId, loaderId, errorText} = await send("Page.navigate", {url: want.href})
        if (errorText) throw new Error(`Cannot open ${want.href}: ${errorText}`)
        const key = `${frameId}/${loaderId}`
        if (!loaded.has(key)) {
          await new Promise((resolve, reject) => {
            const deadline = setTimeout(() => reject(new Error(`No DOMContentLoaded for ${want.href}`)), TIMEOUT)
            onLoaded = observed => {
              if (observed !== key) return
              clearTimeout(deadline)
              onLoaded = null
              resolve()
            }
          })
        }
        await expect(want)
      },
      async click(from, want, selector, kind) {
        stage = `click ${selector} (${kind}) from ${from.href} to ${want.href}`
        const click = {selector, href: want.href, kind}
        await expect(want, {from: from.href, click, retainPage: kind === "patch"}, async () => {
          const point = await call("point", click, true)
          await send("Input.dispatchMouseEvent", {type: "mouseMoved", ...point})
          // Hover reveals the row's edit button. Recheck the actual hit target
          // before dispatching a trusted mouse click, not element.click().
          const hit = await call("point", click, false)
          await send("Input.dispatchMouseEvent", {type: "mousePressed", button: "left", buttons: 1, clickCount: 1, ...hit})
          await send("Input.dispatchMouseEvent", {type: "mouseReleased", button: "left", clickCount: 1, ...hit})
        })
      },
      async traverse(direction, from, want, retainPage) {
        stage = `history ${direction} from ${from.href} to ${want.href}`
        await expect(want, {from: from.href, direction: direction === "back" ? "backward" : "forward", retainPage},
          () => evaluate(`history.${direction}()`))
      },
    })
  } catch (error) {
    failed = true
    const diagnostic = await evaluate?.("window.__workbenchLifecycle?.diagnostic()", 2000).catch(() => undefined)
    throw new Error(`${name} — ${stage}: ${error.message}` +
      (diagnostic && !error.message.includes("\nObservation:") ? `\nObservation: ${JSON.stringify(diagnostic, null, 2)}` : "") +
      (messages.length ? `\nRecent browser messages:\n${messages.join("\n")}` : ""), {cause: error})
  } finally {
    unsubscribe?.()
    try {
      await cdp.send("Target.disposeBrowserContext", {browserContextId})
    } catch (error) {
      if (!failed) throw error
      console.error(`Could not dispose failed browser tab: ${error.message}`)
    }
  }
  console.log(`PASS: ${name}`)
}

async function main(env) {
  if (!env.WORKBENCH_BASE_URL) {
    console.log("SKIP: set WORKBENCH_BASE_URL and WORKBENCH_PROJECT_POINT to run against an existing Phoenix dashboard")
    return
  }
  let base
  try { base = new URL(env.WORKBENCH_BASE_URL) } catch { /* Report the same actionable usage error below. */ }
  if (!base || !["http:", "https:"].includes(base.protocol) || base.pathname !== "/" ||
      base.username || base.password || base.search || base.hash) {
    throw new Error("WORKBENCH_BASE_URL must be the dashboard's HTTP(S) origin, e.g. http://127.0.0.1:4000")
  }
  const project = env.WORKBENCH_PROJECT_POINT
  if (!project?.startsWith("vct:///workspaces/") || !project.slice("vct:///workspaces/".length).trim()) {
    throw new Error("Set WORKBENCH_PROJECT_POINT to an existing local workspace point, e.g. vct:///workspaces/example (not a repository path)")
  }
  function route(path, page, query = {}, content) {
    const url = new URL(path, base)
    url.search = new URLSearchParams(query).toString()
    return {href: url.href, page, content, project: query.project}
  }
  const tasks = route("/tasks", "tasks")
  const agents = route("/agents", "agents")
  const overview = route("/projects", "dashboard", {project}, "#workbench-project-overview")
  const settings = route("/projects/settings", "project_settings", {project}, "#project-settings-editor")
  const composer = route("/projects", "dashboard", {project, wb_task: "1"}, "#workbench-task-composer")

  await withChrome(async cdp => {
    // No warm-up navigation or seeded storage: the direct Settings visit must
    // make Settings the remembered/current tab before clicking the same row.
    await withPage(cdp, "Direct Project Settings → current workspace row patches to Projects", async page => {
      const currentRow = `${PROJECT_ROW}.is-current[aria-current=page]`
      await page.direct({...settings, links: [
        {selector: currentRow, href: overview.href, kind: "patch"},
        {selector: SETTINGS_TAB, href: settings.href},
      ]})
      await page.click(settings, overview, currentRow, "patch")
    })
    await withPage(cdp, "Tasks → Agents → Back → Forward replaces only the routed root", async page => {
      await page.direct({...tasks, links: [{selector: "#sidebar a", href: agents.href, kind: "redirect"}]})
      await page.click(tasks, agents, "#sidebar a", "redirect")
      await page.traverse("back", agents, tasks, false)
      await page.traverse("forward", tasks, agents, false)
    })
    await withPage(cdp, "Projects → Project Settings → Back → Forward retains the Projects root", async page => {
      // Explicit composer entry has no automatic Assistant handoff. It also
      // keeps this history test independent of the transient overview above.
      await page.direct({...composer, links: [{selector: PROJECT_EDIT, href: settings.href, kind: "patch"}]})
      await page.click(composer, settings, PROJECT_EDIT, "patch")
      await page.traverse("back", settings, composer, true)
      await page.traverse("forward", composer, settings, true)
    })
  }, {binary: env.CHROME_BIN, noSandbox: env.CHROME_NO_SANDBOX === "1"})
}

main(process.env).catch(error => {
  console.error(`FAIL: ${error.message}`)
  process.exitCode = 1
})
