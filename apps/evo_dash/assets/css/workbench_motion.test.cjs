const test = require("node:test");
const assert = require("node:assert/strict");
const {readFileSync} = require("node:fs");
const {join} = require("node:path");

// Source contracts, not a browser/cascade simulator. No npm dependencies.
const workbenchCss = readFileSync(join(__dirname, "workbench.css"), "utf8")
  .replace(/\/\*[\s\S]*?\*\//g, "");
const motionCss = readFileSync(join(__dirname, "motion.css"), "utf8")
  .replace(/\/\*[\s\S]*?\*\//g, "");

function blocks(header, source = workbenchCss) {
  const result = [];
  for (let start = source.indexOf(header); start !== -1; start = source.indexOf(header, start + 1)) {
    const open = source.indexOf("{", start + header.length);
    if (source.slice(start + header.length, open).trim()) continue;
    let depth = 1;
    let end = open + 1;
    for (; end < source.length && depth; end++) {
      if (source[end] === "{") depth++;
      if (source[end] === "}") depth--;
    }
    assert.equal(depth, 0, `unclosed block: ${header}`);
    result.push(source.slice(open + 1, end - 1));
  }
  assert.ok(result.length, `missing block: ${header}`);
  return result;
}

function declarations(body) {
  return body.split(";").map(part => part.trim()).filter(Boolean)
    .map(part => part.split(":").map(value => value.trim()));
}

function values(body) {
  return Object.fromEntries(declarations(body));
}

// Every LEAF rule of a source string with its full selector list. Nested
// @media wrappers are skipped implicitly: their bodies contain further braces,
// so the pattern only ever matches the innermost rules.
function leafRules(source = workbenchCss) {
  return [...source.matchAll(/([^{}]+)\{([^{}]*)\}/g)].map(match => ({
    selectors: match[1].trim().split(/,\s*/),
    body: match[2]
  }));
}

function selectorsOf(rule) {
  return rule.selectors.map(selector => selector.replace(/\s+/g, ""));
}

// The shared exit geometry selector pair every direction interpolates from/into.
const PANEL_STATES = ["closed", "closing"].map(state => `.workbench-history[data-panel-state="${state}"]`);
const SPLIT_DOCK = ":where(#workbench-chrome) .workbench-history";
const DOCKED = "@media (min-width: 1280px)";
const DRAWER = "@media (max-width: 1279.98px)";
const REDUCED = "@media (prefers-reduced-motion: reduce)";

function panelFamily(rule) {
  const selectors = selectorsOf(rule);
  return PANEL_STATES.every(state => selectors.includes(state));
}

function rulesIn(media) {
  return blocks(media).flatMap(body => leafRules(body));
}

test("the right panel transitions with the shared motion tokens only", () => {
  // Locate the transition-bearing panel rule without assuming the drawer or
  // reduced-motion blocks have any particular position in the stylesheet.
  const transitionBodies = blocks(".workbench-history")
    .filter(body => "transition" in values(body))
    .filter(body => body.includes("var(--motion-slow)"));
  assert.equal(transitionBodies.length, 1, "expected exactly one token-driven .workbench-history transition");

  const panel = values(transitionBodies[0]);
  assert.equal(panel["--workbench-dock-width"], "var(--workbench-right-width, 21rem)");
  assert.equal(panel.flex, "0 0 var(--workbench-dock-width)", "the base flex layout still uses the configured width");
  const transition = panel.transition;
  const parts = transition.split(",").map(part => part.trim());
  assert.deepEqual(parts.map(part => part.split(/\s+/)[0]), [
    "transform",
    "opacity",
    "flex-basis",
    "padding",
    "border-inline-start-width"
  ]);
  for (const part of parts) {
    assert.equal(part, `${part.split(/\s+/)[0]} var(--motion-slow) var(--motion-ease-out)`);
  }

  // No literal may sneak back in beside the tokens.
  const literals = transition.replace(/var\(--[a-z-]+\)/g, "");
  assert.doesNotMatch(literals, /\d+(\.\d+)?ms|\d+(\.\d+)?s\b/, "bare duration in the panel transition");
  assert.doesNotMatch(literals, /\b(ease-out|ease-in|ease|linear)\b/, "literal easing in the panel transition");

  // The tokens resolve to the timing this rule used to hard-code.
  const motionTokens = values(blocks(":root", motionCss)[0]);
  assert.equal(motionTokens["--motion-slow"], "220ms");
  assert.equal(motionTokens["--motion-ease-out"], "cubic-bezier(.16, 1, .3, 1)");
});

test("closed and closing share ONE exit geometry", () => {
  const shared = leafRules().filter(panelFamily).filter(rule => {
    const declared = values(rule.body);
    return ["opacity", "transform", "pointer-events"].every(property => property in declared);
  });
  assert.equal(shared.length, 1, "expected one shared closed+closing geometry rule");

  const geometry = values(shared[0].body);
  assert.equal(geometry.opacity, "0");
  assert.equal(geometry["pointer-events"], "none");
  assert.match(geometry.transform, /^translateX\(/, "the closed panel slides instead of snapping");
});

test("hidden keeps owning display for both right panels and their backdrop", () => {
  const hiddenRules = leafRules().filter(rule => {
    const selectors = selectorsOf(rule);
    return ["#workbench-history", "#workbench-git", "#workbench-history-overlay"]
      .every(selector => selectors.includes(`${selector}[hidden]`));
  });
  assert.equal(hiddenRules.length, 1);
  assert.equal(values(hiddenRules[0].body).display, "none");

  // Neither the base panel variants nor any state rule may re-show a hidden panel.
  for (const rule of leafRules()) {
    if (rule.selectors.some(selector => /\.workbench-history(?:$|[:\[])/.test(selector))) {
      assert.equal("display" in values(rule.body), false, `unexpected display on ${rule.selectors.join(", ")}`);
    }
  }
});

test("both dock layouts collapse the same state family without a residual column", () => {
  const docked = rulesIn(DOCKED).filter(panelFamily);
  assert.equal(docked.length, 1);
  assert.deepEqual(values(docked[0].body), {
    "flex-basis": "0",
    width: "0",
    "padding-inline": "0",
    "padding-block": "0",
    "border-inline-start-width": "0"
  });
});

test("the split dock transitions its grid-contributing width instead of flex basis", () => {
  const findSplit = rules => rules.filter(rule => rule.selectors.includes(SPLIT_DOCK));
  const split = findSplit(rulesIn(DOCKED));
  assert.equal(split.length, 1);
  assert.equal(findSplit(leafRules()).length, 1, "the grid-width override belongs only at docked widths");
  const dock = values(split[0].body);
  assert.equal(dock.width, "var(--workbench-dock-width)");
  assert.deepEqual(dock["transition-property"].split(/,\s*/), [
    "transform", "opacity", "width", "padding", "border-inline-start-width"
  ]);
  assert.equal(dock.transition, undefined, "keep the base token timing when retargeting properties");
});

test("the narrow drawer stays fixed above the backdrop and slides fully off the edge", () => {
  const narrow = rulesIn(DRAWER);
  const [drawer] = narrow.filter(rule => rule.selectors.includes(".workbench-history"));
  const [overlay] = narrow.filter(rule => rule.selectors.includes("#workbench-history-overlay"));
  const pane = values(drawer.body);
  const backdrop = values(overlay.body);
  assert.equal(pane.position, "fixed");
  assert.equal(pane.inset, "0 0 0 auto");
  assert.equal(pane.width, "min(22rem, 92vw)");
  assert.equal(pane["overscroll-behavior"], "contain");
  assert.equal(backdrop.position, "fixed");
  assert.equal(backdrop.inset, "0");
  const [menu] = leafRules().filter(rule => rule.selectors.includes(".workbench-project-menu"));
  assert.ok(Number(backdrop["z-index"]) > Number(values(menu.body)["z-index"]));
  assert.ok(Number(pane["z-index"]) > Number(backdrop["z-index"]));

  const exit = narrow.filter(panelFamily);
  assert.equal(exit.length, 1);
  assert.deepEqual(values(exit[0].body), {transform: "translateX(100%)"});
});

test("the reduced-motion guard overrides both the base and split dock transitions", () => {
  const panelGuard = rule => selectorsOf(rule).includes(".workbench-history") && "transition" in values(rule.body);
  const guards = rulesIn(REDUCED).filter(panelGuard);
  assert.equal(guards.length, 1);
  assert.equal(values(guards[0].body).transition, "none");

  // :where() keeps the split override at the base rule's specificity, so the
  // later reduced-motion shorthand also resets the split transition-property.
  const reducedPanel = blocks(REDUCED).find(body => leafRules(body).some(panelGuard));
  const splitOverride = workbenchCss.indexOf(SPLIT_DOCK);
  assert.ok(splitOverride >= 0 && workbenchCss.indexOf(reducedPanel) > splitOverride,
    "the panel's reduced-motion shorthand must follow the split transition-property");
});

test("history selection animates only the local pill and only with motion enabled", () => {
  const pill = ".workbench-history-switch [data-workbench-kind]::before";
  const pillRules = blocks(pill).map(values);
  const resting = pillRules.find(rule => rule.transform);
  assert.equal(resting.opacity, "0");
  assert.match(resting.transform, /^scale\(\.\d+\)$/);
  assert.equal(resting["pointer-events"], "none");

  const [selected] = blocks('.workbench-history-switch [data-workbench-kind][aria-pressed="true"]::before');
  assert.deepEqual(values(selected), {opacity: "1", transform: "none"});

  const allTransitions = pillRules.filter(rule => rule.transition);
  const motionAllowed = blocks("@media (prefers-reduced-motion: no-preference)")
    .flatMap(body => leafRules(body))
    .filter(rule => rule.selectors.includes(pill));
  assert.equal(allTransitions.length, 1);
  assert.equal(motionAllowed.length, 1);
  assert.equal(values(motionAllowed[0].body).transition, allTransitions[0].transition);
  assert.deepEqual(allTransitions[0].transition.split(",").map(part => part.trim()), [
    "opacity var(--motion-fast) var(--motion-ease-out)",
    "transform var(--motion-fast) var(--motion-ease-out)"
  ]);
});

test("the accent pill tint contract stays untouched", () => {
  assert.match(workbenchCss, /\.workbench-row\.is-current\s*\{[^}]*background:\s*var\(--workbench-selected\)/);
});
