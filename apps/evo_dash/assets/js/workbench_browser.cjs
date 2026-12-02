// Opt in from the repository root: node apps/evo_dash/assets/js/workbench_browser.cjs
// Requires Node.js 20+ and Chrome with the Navigation API; no builds or package installs.
// CHROME_BIN overrides google-chrome. Use CHROME_NO_SANDBOX=1 only in an already
// isolated environment that cannot run Chrome's sandbox. Only local fixture code is loaded.
const {spawn} = require("node:child_process")
const {once} = require("node:events")
const {mkdtemp, readFile, rm} = require("node:fs/promises")
const {createServer} = require("node:http")
const {tmpdir} = require("node:os")
const {join} = require("node:path")

async function main() {
  const fixture = await readFile(join(__dirname, "workbench_browser.html"))
  const profile = await mkdtemp(join(tmpdir(), "workbench-browser-"))
  let report, chrome, exited, deadline, response, stderr = ""
  const result = new Promise(resolve => { report = resolve })

  const server = createServer(async (req, res) => {
    const path = req.url.split("?")[0]
    if (req.method === "POST" && path === "/__result") {
      req.setEncoding("utf8")
      let body = ""
      for await (const part of req) body += part
      res.writeHead(204).end()
      report(JSON.parse(body))
      return
    }
    if (req.method === "GET" && ["/tasks", "/projects/settings"].includes(path)) {
      res.writeHead(200, {"Content-Type": "text/html; charset=utf-8"}).end(fixture)
      return
    }
    // esbuild normally resolves these extensionless relative ESM imports. Serve
    // the files verbatim, with the same resolution, rather than rewriting source.
    const match = /^\/hooks\/([a-z_]+)(?:\.js)?$/.exec(path)
    if (req.method === "GET" && match) {
      try {
        const source = await readFile(join(__dirname, "hooks", match[1] + ".js"))
        res.writeHead(200, {"Content-Type": "text/javascript; charset=utf-8"}).end(source)
        return
      } catch (error) {
        if (error.code !== "ENOENT") {
          res.writeHead(500).end(error.message)
          return
        }
      }
    }
    res.writeHead(404).end()
  })

  try {
    server.listen(0, "127.0.0.1")
    await once(server, "listening")
    const url = `http://127.0.0.1:${server.address().port}/tasks?task=task-42&node=remote-a`
    chrome = spawn(process.env.CHROME_BIN || "google-chrome", [
      "--headless", `--user-data-dir=${profile}`, "--window-size=1440,900",
      "--no-first-run", "--disable-background-networking", "--disable-dev-shm-usage",
      ...(process.env.CHROME_NO_SANDBOX === "1" ? ["--no-sandbox"] : []), url,
    ], {
      env: {...process.env, XDG_CONFIG_HOME: profile, XDG_CACHE_HOME: profile},
      stdio: ["ignore", "ignore", "pipe"],
    })
    chrome.stderr.on("data", chunk => { stderr = (stderr + chunk).slice(-4000) })
    exited = new Promise((resolve, reject) => {
      chrome.once("exit", resolve)
      chrome.once("error", reject)
    })
    response = await Promise.race([
      result,
      exited.then(code => { throw new Error(`Chrome exited before reporting (${code})\n${stderr}`) }),
      // Only a failure deadline; the browser's assertions never wait on a timer.
      new Promise((_, reject) => {
        deadline = setTimeout(() => reject(new Error(`No browser result within 20s\n${stderr}`)), 20_000)
      }),
    ])
  } finally {
    clearTimeout(deadline)
    chrome?.kill()
    if (exited) await exited.catch(() => {}) // The race above reports launch errors.
    server.close()
    server.closeAllConnections()
    // Chrome's helper processes can finish writing just after the main process exits.
    await rm(profile, {recursive: true, force: true, maxRetries: 5})
  }
  if (!response.ok) throw new Error(response.message)
  console.log(`PASS: ${response.message}`)
}

main().catch(error => {
  console.error(error.message)
  process.exitCode = 1
})
