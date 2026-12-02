// Minimal Chrome DevTools Protocol transport for the opt-in live browser check.
// Chrome's debugging pipe carries NUL-delimited JSON on fd 3 (write) / fd 4
// (read). No open debugging port, WebSocket client, or automation dependency.
const {spawn} = require("node:child_process")
const {mkdtemp, rm} = require("node:fs/promises")
const {tmpdir} = require("node:os")
const {join} = require("node:path")
const {setTimeout: delay} = require("node:timers/promises")

async function withChrome(run, {binary = "google-chrome", noSandbox = false} = {}) {
  const profile = await mkdtemp(join(tmpdir(), "workbench-live-browser-"))
  let chrome, exited, cdp, stderr = ""
  try {
    chrome = spawn(binary, [
      "--headless", "--remote-debugging-pipe", `--user-data-dir=${profile}`,
      "--window-size=1440,900", "--no-first-run", "--no-default-browser-check",
      "--disable-background-networking", "--disable-dev-shm-usage",
      ...(noSandbox ? ["--no-sandbox"] : []), "about:blank",
    ], {
      env: {...process.env, HOME: profile, XDG_CONFIG_HOME: profile, XDG_CACHE_HOME: profile},
      stdio: ["ignore", "ignore", "pipe", "pipe", "pipe"],
    })
    chrome.stderr.on("data", chunk => { stderr = (stderr + chunk).slice(-3000) })
    cdp = connect(chrome.stdio[3], chrome.stdio[4])
    exited = new Promise(resolve => {
      chrome.once("error", error => {
        cdp.stop(new Error(`Cannot launch ${binary}: ${error.message} (check CHROME_BIN)`))
        resolve()
      })
      chrome.once("close", (code, signal) => {
        cdp.stop(new Error(`Chrome closed (${signal || code})`))
        resolve()
      })
    })
    await cdp.send("Browser.getVersion")
    return await run(cdp)
  } catch (error) {
    throw new Error(error.message + (stderr ? `\nChrome stderr (tail):\n${stderr.trimEnd()}` : ""), {cause: error})
  } finally {
    if (chrome && exited) {
      await cdp.send("Browser.close", {}, undefined, 2000).catch(() => {})
      // Cleanup escalation only, not used to synchronize browser assertions.
      if (!await Promise.race([exited.then(() => true), delay(2000, false, {ref: false})])) {
        chrome.kill("SIGKILL")
        await exited
      }
    }
    await rm(profile, {recursive: true, force: true, maxRetries: 5})
  }
}

function connect(input, output) {
  const pending = new Map()
  const listeners = new Set()
  let nextId = 0, buffer = "", closed
  function stop(error) {
    if (closed) return
    closed = error
    for (const callback of pending.values()) callback(error)
  }
  input.on("error", stop)
  output.on("error", stop)
  output.setEncoding("utf8")
  output.on("data", chunk => {
    buffer += chunk
    let end
    while ((end = buffer.indexOf("\0")) !== -1) {
      const json = buffer.slice(0, end)
      buffer = buffer.slice(end + 1)
      let message
      try {
        message = JSON.parse(json)
      } catch (error) {
        stop(new Error(`Invalid Chrome DevTools Protocol message: ${error.message}`))
        return
      }
      if (message.id) pending.get(message.id)?.(null, message)
      else for (const listener of listeners) listener(message)
    }
  })
  return {
    stop,
    subscribe(listener) {
      listeners.add(listener)
      return () => listeners.delete(listener)
    },
    async send(method, params = {}, sessionId, timeoutMs = 15_000) {
      if (closed) throw closed
      const id = ++nextId
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => finish(new Error(`CDP ${method} timed out (${timeoutMs} ms)`)), timeoutMs)
        function finish(error, response) {
          clearTimeout(timer)
          pending.delete(id)
          if (error) reject(error)
          else if (response.error) reject(new Error(`CDP ${method}: ${response.error.message}`))
          else resolve(response.result)
        }
        pending.set(id, finish)
        input.write(JSON.stringify({id, method, params, sessionId}) + "\0")
      })
    },
  }
}

module.exports = {withChrome}
