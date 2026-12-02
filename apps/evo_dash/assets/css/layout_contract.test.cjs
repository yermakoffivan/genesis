// The in-shell height contract, as a source-level test.
//
// Contract (detail: assets/css/CONTEXT.md):
//   * `body` and `#app-layout` own the viewport height (`h-dvh`, with the
//     mobile `--app-vh` override on `#app-layout`). The fixed mobile sidebar
//     may also fill the viewport. In the split shell, the routed page host
//     owns `main#main-content`; the chrome supplies its geometry via an empty
//     page slot. Simple navigation keeps main in its own in-flow shell row.
//   * an in-shell page that must FILL main uses `.shell-fill`
//     (`height: 100%; min-height: 0`) instead of re-deriving the viewport, so no
//     page content may compute `height`/`min-height` from `vh`/`dvh` and no page
//     markup may use `h-screen`/`min-h-screen`.
//   * `--shell-topbar-h` (on `#app-layout`) is the ONE value a `max-height` cap
//     may use to account for the shell chrome.
//
// Two things are NOT violations, and this file encodes WHY:
//   * `max-height` caps — a cap can only shrink a box, never make it taller than
//     its parent, so it cannot reintroduce page overflow. Only `height` /
//     `min-height` can.
//   * TOP-LAYER / viewport-anchored surfaces — native `<dialog>` (and its
//     `.modal` / `.modal-box` content, the `.workbench-window*` panels and the
//     settings iframe inside one), `position: fixed` popovers/toasts
//     (`.agents-legend-tip`) — are detached from the shell's flow by the browser
//     itself, so measuring their own height against the viewport is legitimate.
//     (`#workbench-settings-frame` is the iframe INSIDE the native
//     `<dialog class="workbench-window">`, hence top-layer too.)
//
// Pure source text, no browser and no npm dependencies: the shipped CSS/markup is
// read with `fs.readFileSync`, exactly like motion.test.cjs and
// workbench_motion.test.cjs. The RENDERED half of the contract is
// test/evo_dash_web/live/layout_height_contract_test.exs.
const test = require("node:test");
const assert = require("node:assert/strict");
const {readFileSync, readdirSync} = require("node:fs");
const {join, relative} = require("node:path");

const APP_DIR = join(__dirname, "..", "..");
const CSS_FILES = ["app.css", "workbench.css"].map(name => ({
  name,
  path: join(__dirname, name),
  // Comments are blanked, not deleted, so reported line numbers stay true.
  source: readFileSync(join(__dirname, name), "utf8")
    .replace(/\/\*[\s\S]*?\*\//g, comment => comment.replace(/[^\n]/g, " "))
}));
const css = Object.fromEntries(CSS_FILES.map(file => [file.name, file.source]));

// `100vh` / `90dvh` / `100svh` / `100lvh` — a viewport unit attached to a
// number. Deliberately NOT a bare `vh` match: `var(--app-vh)` and `--shell-topbar-h`
// are sanctioned tokens, only the unit suffix is forbidden.
const VIEWPORT_UNIT = /\b\d+(?:\.\d+)?(?:d|s|l)?vh\b/;

function declarations(body) {
  return body
    .split(";")
    .map(part => part.trim())
    .filter(Boolean)
    .map(part => {
      const colon = part.indexOf(":");
      return colon === -1
        ? null
        : [part.slice(0, colon).trim(), part.slice(colon + 1).trim()];
    })
    .filter(Boolean);
}

function values(body) {
  return Object.fromEntries(declarations(body));
}

// The innermost rules of a source string: `@media` wrappers are skipped
// implicitly because their prelude is followed by a NESTED `{`, so only real
// leaf rules ever match.
function leafRules(file) {
  return [...css[file].matchAll(/([^{}]+)\{([^{}]*)\}/g)].map(match => {
    const selectorText = match[1].trim().replace(/\s+/g, " ");
    const bodyStart = match.index + match[1].length;
    return {
      file,
      line: css[file].slice(0, bodyStart).split("\n").length,
      selectorText,
      selectors: selectorText.split(",").map(selector => selector.trim()),
      body: match[2],
      declarations: declarations(match[2])
    };
  });
}

// A whole block by its header (used for the `@media` preludes).
function blocks(header, source) {
  const found = [];
  for (let start = source.indexOf(header); start !== -1; start = source.indexOf(header, start + 1)) {
    const tail = start + header.length;
    const open = source.indexOf("{", tail);
    if (open === -1 || source.slice(tail, open).trim()) continue;
    let depth = 1;
    let end = open + 1;
    for (; end < source.length && depth; end++) {
      if (source[end] === "{") depth++;
      if (source[end] === "}") depth--;
    }
    assert.equal(depth, 0, `unclosed block: ${header}`);
    found.push(source.slice(open + 1, end - 1));
  }
  return found;
}

test("the split workbench keeps a measurable center without subgrid", () => {
  const workbench = css["workbench.css"];
  const [fallback] = blocks("@supports not (grid-template-columns: subgrid)", workbench);
  assert.ok(fallback, "the shared grid needs a fallback for engines without subgrid");

  const flattened = [...fallback.matchAll(/([^{}]+)\{[^{}]*display:\s*contents\b[^{}]*\}/g)]
    .flatMap(([, selectors]) => selectors.split(",").map(selector => selector.trim()))
    .sort();
  assert.deepEqual(flattened, [
    "#workbench-shell",
    "#workbench-shell #shell-row",
    "#workbench-shell .workbench-main",
    "#workbench-shell > #workbench-chrome"
  ]);
  assert.match(fallback, /#workbench-shell \.workbench-center\s*\{[^}]*display:\s*flex\b/);
  const [standard] = blocks("@supports (grid-template-columns: subgrid)", workbench);
  assert.match(standard, /grid-template:\s*subgrid\s*\/\s*subgrid/);
  assert.equal(
    values(blocks("#workbench-chrome .workbench-center", workbench)[0])["grid-area"],
    "topbar / canvas / bottom / right-resize"
  );
});

test("fixed workbench dialogs layer above the right drawer but below flashes", () => {
  const workbench = css["workbench.css"];
  const layouts = readFileSync(join(APP_DIR, "lib/evo_dash_web/components/layouts.ex"), "utf8");
  const flashZ = Number(layouts.match(/def flash_group\(assigns\) do\s*~H"""\s*<div\b[^>]*\bz-\[(\d+)\]/)?.[1]);
  const drawer = leafRules("workbench.css").find(rule =>
    rule.selectors.includes(".workbench-history") && values(rule.body).position === "fixed"
  );
  const drawerZ = Number(values(drawer?.body ?? "")["z-index"]);
  const overlayZ = selector => Number(values(blocks(selector, workbench)[0] ?? "")["z-index"]);
  const issuesZ = overlayZ("#app-layout div#github-issues-modal");
  const quitZ = overlayZ("#app-layout #workbench-page > .fixed:has(#desktop-quit-confirm-btn)");

  assert.ok(drawerZ < issuesZ && issuesZ < flashZ, "Issues must cover the open Git drawer from either owner");
  assert.ok(drawerZ < quitZ && quitZ < flashZ, "the desktop quit prompt must cover an open drawer");
});

// --- the allowlist: the shell roots and the top-layer surfaces -------------
const SHELL_ROOT = [/^body$/, /^#app-layout(?![\w-])/, /^#sidebar$/, /^html$/];
const TOP_LAYER = [
  /^dialog(?![\w-])/, // a native <dialog> is in the top layer
  /^\.modal(?![\w-])/, // ...and so is its DaisyUI content
  /\.modal-box\b/,
  /^\.workbench-window(?![\w-])/, // the native dialog class and its backdrop
  /^(?:#workbench-window-content )?\.workbench-window-page$/, // the separate iframe document
  /^#workbench-settings-frame$/, // the iframe INSIDE <dialog class="workbench-window">
  /^\.agents-legend-tip$/ // a position: fixed element appended to <body>
];

function allowlisted(rule) {
  const fixed = rule.declarations.some(([property, value]) => property === "position" && value === "fixed");
  if (fixed) return true;
  return rule.selectors.some(
    selector => SHELL_ROOT.some(pattern => pattern.test(selector)) ||
      TOP_LAYER.some(pattern => pattern.test(selector))
  );
}

test("the document body owns viewport height and the mobile shell honors --app-vh", () => {
  const rootLayout = readFileSync(
    join(APP_DIR, "lib/evo_dash_web/components/layouts/root.html.heex"),
    "utf8"
  );

  const body = rootLayout.match(/<body\b[^>]*>/);
  assert.ok(body, "components/layouts/root.html.heex: <body> is missing");
  const bodyClasses = classTokens(body[0]);
  assert.ok(bodyClasses.includes("h-dvh"), "root.html.heex: <body> must carry h-dvh");
  assert.ok(bodyClasses.includes("overflow-hidden"), "root.html.heex: <body> must carry overflow-hidden");

  // The mobile keyboard override: the shell (not a page) shrinks to --app-vh.
  const mobile = blocks("@media (max-width: 640px)", css["app.css"])
    .flatMap(body => [...body.matchAll(/([^{}]+)\{([^{}]*)\}/g)])
    .map(match => ({selector: match[1].trim(), body: match[2]}))
    .filter(rule => rule.selector === "#app-layout");

  assert.equal(mobile.length, 1, "app.css: expected ONE @media (max-width: 640px) #app-layout override");
  assert.equal(
    values(mobile[0].body).height,
    "var(--app-vh, 100dvh)",
    "app.css: the mobile shell root must shrink to var(--app-vh, 100dvh)"
  );
});

test(".shell-fill is the ONE in-shell fill utility (height 100% + min-height 0)", () => {
  const rules = leafRules("app.css").filter(rule => rule.selectors.includes(".shell-fill"));
  assert.equal(rules.length, 1, "app.css: .shell-fill must be defined exactly once");
  assert.deepEqual(
    values(rules[0].body),
    {height: "100%", "min-height": "0"},
    "app.css: .shell-fill must be `height: 100%; min-height: 0` — a definite height that may shrink"
  );
});

test("--shell-topbar-h is defined once on #app-layout and consumed by .workbench-top", () => {
  const definitions = CSS_FILES.flatMap(file =>
    [...file.source.matchAll(/(^|[\s{;])--shell-topbar-h\s*:\s*([^;]+);/g)].map(match => ({
      file: file.name,
      line: file.source.slice(0, match.index).split("\n").length,
      value: match[2].trim()
    }))
  );

  assert.equal(
    definitions.length,
    1,
    `--shell-topbar-h must be DEFINED exactly once (found ${definitions
      .map(definition => `${definition.file}:${definition.line}`)
      .join(", ")})`
  );
  assert.equal(definitions[0].file, "workbench.css");
  assert.equal(definitions[0].value, "var(--workbench-topbar-size, calc(var(--control-h) + var(--card-pad) / 4))");

  // ...and it must live on the shell root, never on a page.
  const host = leafRules("workbench.css").filter(
    rule =>
      rule.selectors.includes("#app-layout") &&
      rule.declarations.some(([property]) => property === "--shell-topbar-h")
  );
  assert.equal(host.length, 1, "workbench.css: define --shell-topbar-h ON #app-layout");

  const topbar = leafRules("workbench.css").filter(rule => rule.selectors.includes(".workbench-top"));
  assert.ok(topbar.length, "workbench.css: .workbench-top is missing");
  const bones = topbar.filter(rule => "flex" in values(rule.body));
  assert.equal(bones.length, 1, "workbench.css: expected ONE .workbench-top flex-basis rule");
  assert.equal(
    values(bones[0].body).flex,
    "0 0 var(--shell-topbar-h)",
    "workbench.css: .workbench-top must consume var(--shell-topbar-h), not a duplicated literal"
  );
  assert.doesNotMatch(
    bones[0].body,
    /3\.5rem/,
    "workbench.css: .workbench-top must not repeat the 3.5rem literal beside the token"
  );
});

test("--shell-titlebar-h is 0px in a browser and one row under [data-desktop]", () => {
  const definitions = CSS_FILES.flatMap(file =>
    [...file.source.matchAll(/(^|[\s{;])--shell-titlebar-h\s*:\s*([^;]+);/g)].map(match => ({
      file: file.name,
      line: file.source.slice(0, match.index).split("\n").length,
      value: match[2].trim()
    }))
  );

  assert.equal(
    definitions.length,
    2,
    `--shell-titlebar-h must be DEFINED exactly twice — 0px on #app-layout and var(--row-h) ` +
      `under [data-desktop="true"] (found ${definitions
        .map(definition => `${definition.file}:${definition.line} = ${definition.value}`)
        .join(", ")})`
  );

  const browser = leafRules("workbench.css").filter(
    rule =>
      rule.selectors.includes("#app-layout") &&
      rule.declarations.some(([property]) => property === "--shell-titlebar-h")
  );
  assert.equal(browser.length, 1, "workbench.css: define --shell-titlebar-h ON #app-layout");
  assert.equal(
    values(browser[0].body)["--shell-titlebar-h"],
    "0px",
    "workbench.css: a browser render must keep the strip token at 0px, so no offset moves"
  );

  const desktop = leafRules("workbench.css").filter(
    rule =>
      rule.selectors.includes('#app-layout[data-desktop="true"]') &&
      rule.declarations.some(([property]) => property === "--shell-titlebar-h")
  );
  assert.equal(
    desktop.length,
    1,
    'workbench.css: a desktop window sets --shell-titlebar-h on #app-layout[data-desktop="true"]'
  );
  assert.equal(
    values(desktop[0].body)["--shell-titlebar-h"],
    "var(--row-h)",
    "workbench.css: the desktop strip takes one density row, not a literal height"
  );

  // ...and the strip consumes that ONE token for both its basis and its height.
  const strip = leafRules("workbench.css").filter(rule => rule.selectors.includes("#desktop-titlebar"));
  assert.equal(strip.length, 1, "workbench.css: #desktop-titlebar must have ONE base rule");
  const bones = values(strip[0].body);
  assert.equal(bones.flex, "0 0 var(--shell-titlebar-h)", "workbench.css: the strip is an in-flow fixed-basis row");
  assert.equal(bones.height, "var(--shell-titlebar-h)", "workbench.css: the strip height IS the token");
  assert.doesNotMatch(
    strip[0].body,
    /2\.5rem/,
    "workbench.css: the strip must not repeat the row-height literal beside the token"
  );
});

test("no page content computes height/min-height from the viewport", () => {
  const offences = [];

  for (const file of CSS_FILES) {
    for (const rule of leafRules(file.name)) {
      if (allowlisted(rule)) continue;
      for (const [property, value] of rule.declarations) {
        if (property !== "height" && property !== "min-height") continue; // a max-height cap cannot overflow
        if (!VIEWPORT_UNIT.test(value)) continue;
        offences.push(
          `${file.name}:${rule.line}  ${rule.selectorText} { ${property}: ${value} }`
        );
      }
    }
  }

  assert.deepEqual(
    offences,
    [],
    "in-shell page content must not derive its height from the viewport — use .shell-fill " +
      "(height: 100%; min-height: 0) and let #app-layout own the viewport:\n  " +
      offences.join("\n  ")
  );
});

test("the desktop title bar is layer-0 chrome and the fixed surfaces clear it", () => {
  const [strip] = leafRules("workbench.css").filter(rule => rule.selectors.includes("#desktop-titlebar"));
  const declared = values(strip.body);

  assert.equal(
    declared.background,
    "var(--surface-shell)",
    "workbench.css: the strip shares the ONE shell chrome tone"
  );
  assert.equal(
    declared["border-bottom"],
    "1px solid var(--border-hairline)",
    "workbench.css: the strip separates from the canvas with the ONE hairline"
  );
  assert.equal(declared["box-shadow"], undefined, "an in-flow strip never elevates (layer 0)");
  assert.equal(declared["z-index"], undefined, "an in-flow strip needs no stacking order");
  assert.equal(declared.position, undefined, "the strip stays in flow — never fixed or absolute");
  // The strip IS the window's drag surface (the `DesktopTitlebar` hook starts the
  // drag on primary-button pointerdown), so it is chrome: no text selection and
  // no touch scroll gesture may compete with the drag.
  assert.equal(
    declared["touch-action"],
    "none",
    "workbench.css: the strip owns pointer dragging, so a touch/touchpad drag is never a scroll"
  );
  assert.equal(declared["user-select"], "none", "workbench.css: dragging the strip must not select its text");
  assert.equal(declared.cursor, "default", "workbench.css: the strip shows a chrome cursor, not text");
  // The window-control inset is a token so the two OS branches can retarget it.
  assert.equal(
    declared["--titlebar-lead"],
    "var(--page-gutter)",
    "workbench.css: windows/linux lead with the frame gutter"
  );
  assert.equal(declared["padding-inline-start"], "var(--titlebar-lead)");

  // Every chrome-anchored fixed surface clears the strip with an EXPLICIT 0px
  // fallback: `#flash-group` also renders in the `workbench_window` clause,
  // outside #app-layout, where the token is undefined.
  const expectations = [
    ["#sidebar-mobile-toggle-wrap", "calc(var(--shell-titlebar-h, 0px) + .375rem)"],
    ["#flash-group", "calc(var(--shell-titlebar-h, 0px) + 1rem)"],
    ["#guide-panel", "calc(var(--shell-titlebar-h, 0px) + 1rem)"]
  ];
  for (const [selector, top] of expectations) {
    const rules = leafRules("workbench.css").filter(rule => rule.selectors.includes(selector));
    assert.equal(rules.length, 1, `workbench.css: expected ONE ${selector} strip offset rule`);
    assert.equal(
      values(rules[0].body).top,
      top,
      `workbench.css: ${selector} must offset with the always-present 0px fallback`
    );
  }
});

test("the macOS inset and the window controls keep their chrome contract", () => {
  const mac = leafRules("workbench.css").filter(
    rule => rule.selectors.includes('#desktop-titlebar[data-os="macos"]')
  );
  assert.equal(mac.length, 1, "workbench.css: the macOS strip inset rule must exist");
  assert.equal(
    values(mac[0].body)["--titlebar-lead"],
    "5.25rem",
    "workbench.css: macOS reserves the lead for the overlaid native traffic lights"
  );

  const controls = leafRules("workbench.css").filter(
    rule => rule.selectors.includes(".desktop-titlebar-controls")
  );
  assert.equal(controls.length, 1, "workbench.css: .desktop-titlebar-controls needs ONE base rule");
  assert.equal(values(controls[0].body).display, "flex");
  assert.equal(values(controls[0].body).flex, "0 0 auto");

  // The grab gutter is the strip's main drag area; it must stay inert chrome so
  // no selection or touch scroll gesture competes with the hook's pointer drag.
  const drag = leafRules("workbench.css").filter(
    rule => rule.selectors.includes(".desktop-titlebar-drag")
  );
  assert.equal(drag.length, 1, "workbench.css: .desktop-titlebar-drag needs exactly ONE leaf rule");
  const gutter = values(drag[0].body);
  assert.equal(gutter.flex, "1 1 auto", "workbench.css: the grab gutter takes the strip's free width");
  assert.equal(
    gutter["touch-action"],
    "none",
    "workbench.css: a touch/touchpad drag on the grab gutter must not become a scroll"
  );
  assert.equal(gutter.cursor, "default", "workbench.css: the grab gutter shows the chrome cursor");

  const control = leafRules("workbench.css").filter(
    rule => rule.selectors.includes(".desktop-titlebar-control") && "width" in values(rule.body)
  );
  assert.equal(control.length, 1, "workbench.css: .desktop-titlebar-control needs ONE base rule");
  const shape = values(control[0].body);
  assert.equal(shape.display, "grid");
  assert.equal(shape.width, "2.875rem", "workbench.css: a window control keeps a native hit width");
  assert.equal(shape.height, "100%", "workbench.css: a control fills the strip");
  assert.equal(shape.cursor, "default");
  assert.equal(shape.background, "transparent");
  assert.equal(
    shape.transition,
    "background-color .12s ease, color .12s ease",
    "workbench.css: only the control's fill and ink animate"
  );

  const close = leafRules("workbench.css").filter(
    rule => rule.selectors.includes(".desktop-titlebar-control-close:hover")
  );
  assert.equal(close.length, 1, "workbench.css: the close button needs its Windows-style hover");
  assert.equal(values(close[0].body).background, "var(--color-error)");
  assert.equal(values(close[0].body).color, "var(--color-error-content)");

  const reduced = blocks("@media (prefers-reduced-motion: reduce)", css["workbench.css"]);
  assert.ok(
    reduced.some(body => /\.desktop-titlebar-control\s*\{[^}]*transition:\s*none/.test(body)),
    "workbench.css: reduced motion must drop the control transition"
  );
});

// The opening tag around an attribute offset (attributes may span lines).
function tagAround(source, at) {
  const start = source.lastIndexOf("<", at);
  const end = source.indexOf(">", at);
  return start === -1 || end === -1 ? null : source.slice(start, end + 1);
}

function classTokens(tag) {
  const match = tag && tag.match(/class="([^"]*)"/);
  return match ? match[1].split(/\s+/).filter(Boolean) : [];
}

function componentSource(file) {
  return stripComments(readFileSync(join(APP_DIR, "lib/evo_dash_web/components", file), "utf8"));
}

function layoutTemplate(signature) {
  const layouts = componentSource("layouts.ex");
  const start = layouts.indexOf(`  ${signature} do\n`);
  assert.notEqual(start, -1, `layouts.ex: missing ${signature}`);
  const end = layouts.indexOf("\n  end", start);
  const template = layouts.slice(start, end).match(/~H"""([\s\S]*?)"""/);
  assert.ok(template, `layouts.ex: ${signature} must render a template`);
  return template[1];
}

function requireId(source, id, ...tokens) {
  const matches = [...source.matchAll(new RegExp(`\\sid="${id}"`, "g"))];
  assert.equal(matches.length, 1, `expected one #${id} in its template`);
  const tag = tagAround(source, matches[0].index);
  assert.ok(tag, `missing opening tag for #${id}`);
  const classes = classTokens(tag);
  for (const token of tokens) {
    assert.ok(classes.includes(token), `#${id} must carry ${token} (found "${classes.join(" ")}")`);
  }
  return tag;
}

function assertShellRoot(source) {
  const tag = requireId(source, "app-layout", "flex", "flex-col", "h-dvh", "overflow-hidden");
  assert.match(tag, /\sdata-desktop=\{if @desktop\?, do: "true"\}/);
}

function assertTitlebarAndShellRow(source) {
  requireId(source, "shell-row", "flex", "flex-1", "min-h-0", "min-w-0");
  const strip = source.match(/<EvoDashWeb\.DesktopTitlebar\.titlebar\b[^>]*>/);
  assert.ok(strip, "the desktop strip is missing above #shell-row");
  assert.match(strip[0], /:if=\{@desktop\?\}/, "the desktop strip must be gated on @desktop?");
  assert.ok(strip.index < source.indexOf('id="shell-row"'), "the title bar comes before #shell-row");
}

test("the workbench document keeps the routed page host separate from persistent chrome", () => {
  const root = layoutTemplate("defp workbench_root_frame(assigns)");
  const page = layoutTemplate("def app(assigns)");
  const content = layoutTemplate("defp page_content(assigns)");
  const chrome = componentSource("layouts/chrome_frame.html.heex");

  assertShellRoot(root);
  requireId(root, "workbench-page-host");
  assert.match(
    root,
    /<div\b[^>]*\sid="workbench-page-host"[^>]*>\s*\{@inner_content\}\s*<\/div>\s*\{live_render\(@conn,\s*EvoDashWeb\.WorkbenchShell\b/,
    "the routed page host closes before the independent shell mounts"
  );
  const shell = readFileSync(join(APP_DIR, "lib/evo_dash_web/workbench_shell.ex"), "utf8");
  assert.match(stripComments(shell), /%\{socket\s*\|\s*id:\s*"workbench-shell"\}/);

  requireId(page, "workbench-page");
  assert.match(page, /<\.page_content>\{render_slot\(@inner_block\)\}<\/\.page_content>/);
  requireId(content, "main-content", "flex-1", "min-h-0");

  requireId(chrome, "workbench-chrome");
  assertTitlebarAndShellRow(chrome);
  requireId(chrome, "workbench-page-slot");
  assert.match(
    chrome,
    /<div\b[^>]*\sid="workbench-page-slot"[^>]*(?:\/\s*>|>\s*<\/div>)/,
    "the page slot provides geometry only; the chrome does not render page content"
  );
  assert.doesNotMatch(chrome, /\sid="(?:app-layout|workbench-page-host|main-content)"|<\.page_content\b/);
  assert.doesNotMatch(page, /\sid="(?:app-layout|workbench-chrome|shell-row|workbench-page-slot)"/);
});

test("simple navigation retains an in-flow shell row without mounting workbench chrome", () => {
  const simple = layoutTemplate("def app(%{simple_nav: true} = assigns)");
  assertShellRoot(simple);
  assertTitlebarAndShellRow(simple);
  assert.match(simple, /<\.page_content>\{render_slot\(@inner_block\)\}<\/\.page_content>/);
  assert.doesNotMatch(simple, /\sid="(?:workbench-page-host|workbench-chrome|workbench-page-slot|sidebar)"/);
  assert.doesNotMatch(simple, /\b(?:live_render|workbench-top)\b|<\.settings_window\b/);
});

test("the standalone Settings iframe document has its own content root, not a shell row", () => {
  const window = layoutTemplate("def app(%{workbench_window: true} = assigns)");
  requireId(window, "workbench-window-content");
  const main = requireId(window, "main-content", "workbench-window-page");
  assert.match(main, /^<main\b/);
  assert.doesNotMatch(window, /\sid="(?:app-layout|shell-row|workbench-page-host|workbench-page-slot)"/);
});

test("the agents fill chain keeps ONE xl height and ONE both-axis scroller", () => {
  const rules = leafRules("app.css");

  const pageRules = rules.filter(rule => rule.selectors.includes(".agents-page-layout"));
  assert.ok(pageRules.length, "app.css: .agents-page-layout is missing");
  for (const rule of pageRules) {
    assert.doesNotMatch(
      rule.body,
      /calc\(\s*\d+(?:\.\d+)?(?:d|s|l)?vh/,
      `app.css:${rule.line}: .agents-page-layout must not derive its height from the viewport`
    );
  }

  // The xl rule is the ONE that wires the page into main's height.
  const xl = blocks("@media (min-width: 1280px)", css["app.css"])
    .flatMap(body => [...body.matchAll(/([^{}]+)\{([^{}]*)\}/g)])
    .filter(match => match[1].trim() === ".agents-page-layout");
  assert.equal(xl.length, 1, "app.css: expected ONE xl .agents-page-layout rule");
  assert.equal(
    values(xl[0][2]).height,
    "100%",
    "app.css: the xl .agents-page-layout must take height: 100% of main#main-content"
  );
  assert.equal(values(xl[0][2]).overflow, "hidden", "app.css: the xl page must not scroll itself");

  // .cg-scroll stays the ONE both-axis scroller.
  const scroller = rules.filter(rule => rule.selectors.includes(".cg-scroll"));
  assert.ok(scroller.length, "app.css: .cg-scroll is missing");
  const base = scroller.filter(rule => "overflow" in values(rule.body));
  assert.ok(base.length, "app.css: .cg-scroll must declare `overflow: auto`");
  for (const rule of base) {
    assert.equal(
      values(rule.body).overflow,
      "auto",
      `app.css:${rule.line}: .cg-scroll must stay a both-axis scroller (overflow: auto)`
    );
  }
  for (const rule of scroller) {
    const declared = values(rule.body);
    assert.ok(
      !("overflow-x" in declared) || "overflow" in declared,
      `app.css:${rule.line}: never split .cg-scroll into an overflow-x-only scroller`
    );
  }

  // Commits mode hands it the panel height with NO cap.
  const commits = rules.find(rule =>
    rule.selectorText.includes(".agents-tree-body-commits .cg-scroll")
  );
  assert.ok(commits, "app.css: the commits-mode .cg-scroll fill rule is missing");
  assert.deepEqual(
    values(commits.body),
    {"flex": "1 1 auto", "min-height": "0", "max-height": "none", "overflow": "auto"},
    `app.css:${commits.line}: commits mode must drop the max-height cap and fill the panel`
  );
});
test("the agents panels are flat and ONE hairline separates the columns", () => {
  const rules = leafRules("app.css");
  // ONE shared surface rule for BOTH panels: borderless, transparent, no shadow.
  const panels = rules.filter(rule => rule.selectors.includes(".agents-panel"));
  assert.equal(panels.length, 1, "app.css: expected ONE shared .agents-panel rule");
  const chrome = values(panels[0].body);
  assert.equal(chrome.border, "0", "app.css: the agents panels carry no border");
  assert.equal(
    chrome.background,
    "transparent",
    "app.css: the agents panels sit directly on the content canvas"
  );
  assert.equal(chrome["box-shadow"], "none", "app.css: a content surface carries no shadow");
  // Stacked (< xl): ONE horizontal hairline above the detail column.
  const detail = rules.filter(rule => rule.selectors.includes(".agents-detail-col"));
  const stacked = detail.find(
    rule => values(rule.body)["border-block-start"] === "1px solid var(--border-hairline)"
  );
  assert.ok(stacked, "app.css: the stacked detail column needs a horizontal hairline");
  // xl+: the gutter is gone and ONE vertical hairline separates the columns.
  const separated = detail.find(
    rule => values(rule.body)["border-inline-start"] === "1px solid var(--border-hairline)"
  );
  assert.ok(separated, "app.css: the xl detail column needs a vertical hairline separator");
  assert.equal(
    values(separated.body)["border-block-start"],
    "0",
    "app.css: the xl separator replaces the stacked hairline instead of adding to it"
  );
  const xlLeft = rules.find(
    rule => rule.selectors.includes(".agents-left-col") && "padding-inline-end" in values(rule.body)
  );
  assert.equal(
    values(xlLeft.body)["padding-inline-end"],
    "1rem",
    "app.css: the left column keeps symmetric inline padding off the hairline"
  );
  assert.equal(
    values(separated.body)["padding-inline-start"],
    "1rem",
    "app.css: the detail column keeps symmetric inline padding off the hairline"
  );
  // Markup: both panels share the class and carry neither fill nor border utility.
  for (const file of ["tree_panel.ex", "detail_panel.ex"]) {
    const markup = readFileSync(join(APP_DIR, "lib/evo_dash_web/live/agents_live", file), "utf8");
    const card = [...markup.matchAll(/<div class="([^"]*\bagents-panel\b[^"]*)"/g)].map(
      match => match[1]
    );
    assert.equal(card.length, 1, `${file}: expected ONE .agents-panel card`);
    assert.match(card[0], /\bcard\b/, `${file}: the panel keeps the DaisyUI card class`);
    assert.doesNotMatch(
      card[0],
      /\b(?:border|bg-base-100|rounded-lg)\b/,
      `${file}: the panel surface lives in CSS, not in markup utilities`
    );
  }
});

// --- the rendered page markup ---------------------------------------------

// Elixir `#` comments and HEEX `<%!-- --%>` comments are prose, not markup:
// blank them (newlines preserved) so a comment that QUOTES an old rule cannot
// fail the scan.
function stripComments(source) {
  const withoutHeex = source
    .replace(/<%!--[\s\S]*?--%>/g, comment => comment.replace(/[^\n]/g, " "))
    .replace(/<!--[\s\S]*?-->/g, comment => comment.replace(/[^\n]/g, " "));
  let out = "";
  let inString = false;
  for (let index = 0; index < withoutHeex.length; index++) {
    const char = withoutHeex[index];
    if (inString) {
      out += char;
      if (char === "\\") {
        out += withoutHeex[++index] ?? "";
      } else if (char === '"') {
        inString = false;
      }
      continue;
    }
    if (char === '"') {
      inString = true;
      out += char;
      continue;
    }
    if (char === "#") {
      while (index < withoutHeex.length && withoutHeex[index] !== "\n") index++;
      out += "\n";
      continue;
    }
    out += char;
  }
  return out;
}

function markupFiles(root) {
  const excluded = [/\/live\/home_live\//, /\/components\/settings_components\//];
  return readdirSync(root, {recursive: true})
    .map(entry => String(entry).replace(/\\/g, "/"))
    .filter(entry => /\.(ex|heex)$/.test(entry))
    .filter(entry => !excluded.some(pattern => pattern.test(`/${entry}`)))
    .map(entry => ({name: entry, source: stripComments(readFileSync(join(root, entry), "utf8"))}));
}

test("no in-shell page markup uses viewport-sized page content", () => {
  const root = join(APP_DIR, "lib/evo_dash_web");
  const offences = [];

  for (const file of markupFiles(root)) {
    file.source.split("\n").forEach((line, index) => {
      const at = `${file.name}:${index + 1}`;
      // h-screen / min-h-screen on page content. A top-layer or fixed surface
      // is detached from the shell's flow, so it is not page content.
      const overlayLine = /<dialog\b|\bdialog\b|\bmodal\b|\bfixed\b/.test(line);
      if (/\bmin-h-screen\b/.test(line)) {
        offences.push(`${at}  min-h-screen  ${line.trim()}`);
      }
      // `(?<![\w-])` keeps `min-h-screen` from also reporting as `h-screen`.
      if (/(?<![\w-])h-screen\b/.test(line) && !overlayLine) {
        offences.push(`${at}  h-screen  ${line.trim()}`);
      }
      // An inline viewport-derived height is the same violation, spelled by hand.
      if (/style="[^"]*\bmin-height\s*:\s*calc\(\s*\d+(?:\.\d+)?(?:d|s|l)?vh/.test(line)) {
        offences.push(`${at}  inline min-height: calc(<viewport unit> …)  ${line.trim()}`);
      }
    });
  }

  assert.deepEqual(
    offences,
    [],
    "in-shell pages must fill main#main-content instead of sizing against the viewport:\n  " +
      offences.join("\n  ")
  );
});

test("the agents page root and the LiveDashboard iframe carry shell-fill", () => {
  const agents = readFileSync(join(APP_DIR, "lib/evo_dash_web/live/agents_live.html.heex"), "utf8");
  const pageRoot = [...agents.matchAll(/class="([^"]*\bagents-page-layout\b[^"]*)"/g)]
    .map(match => match[1].split(/\s+/))
    .find(classes => classes.includes("agents-page-layout"));

  assert.ok(pageRoot, "agents_live.html.heex: the .agents-page-layout root is missing");
  assert.ok(
    pageRoot.includes("shell-fill"),
    `agents_live.html.heex: the agents page root must carry shell-fill (found "${pageRoot.join(" ")}")`
  );

  // The LiveDashboard iframe lives in the markup (`.html.heex`) of the projects
  // page, not in its `.ex` module: read the template that actually renders it.
  const projectsFile = "lib/evo_dash_web/live/projects_live.html.heex";
  const projects = readFileSync(join(APP_DIR, projectsFile), "utf8");
  const iframe = projects.match(/<iframe\b[\s\S]*?>/);
  assert.ok(iframe, `${projectsFile}: the LiveDashboard iframe is missing`);
  assert.match(
    iframe[0],
    /class="[^"]*\bshell-fill\b/,
    `${projectsFile}: the LiveDashboard iframe must carry shell-fill`
  );
  assert.doesNotMatch(
    iframe[0],
    /calc\(\s*\d+(?:\.\d+)?(?:d|s|l)?vh/,
    `${projectsFile}: the LiveDashboard iframe must not size itself from the viewport`
  );
});
