// Run with: node --test apps/evo_dash/assets/js/hooks/workbench.test.cjs
//
// Exercises the PURE patch-sync probe behind `Workbench.updated()` — "does the
// O(the whole shell) sweep have to re-run after this LiveView patch?" — without
// a browser bundle. The sweep itself (the tab rail, every history row's current
// marker, panel states, Git label and create menu) is gated by this probe.
// Width repair is independent of the sweep and covered through the lifecycle
// seams in workbench_navigation.test.cjs.
//
// Matching the sidebar_collapse.test.cjs convention, the block between the
// source's markers is sliced out and run through node:vm, so the real shipped
// code is what is measured — and the slice runs in a context with NO globals,
// so a probe that started reaching for `document` would throw instead of
// silently passing.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const vm = require('node:vm');

const src = readFileSync(`${__dirname}/workbench.js`, 'utf8');
const start = src.indexOf('// --- Workbench: pure sync probe');
// The block's own end marker: the comment line right after it, above the hook.
const end = src.indexOf('// Workbench hook:', start);
assert.ok(start !== -1 && end > start, 'pure sync probe block not found in workbench.js');
const source = src.slice(start, end);
const {workbenchSyncNeeded, syncStateSignature} = vm.runInContext(
  `${source}\n({workbenchSyncNeeded, syncStateSignature});`,
  vm.createContext({})
);

// One coherent probe state: exactly what the DOM half builds after a sweep
// (the layout dataset, the Git pane's own inputs, the sidebar flags the empty
// state reads, the JS-written re-render marker and the list shapes).
function cleanState(overrides = {}) {
  return {
    dataset: {
      workbenchNode: 'local',
      workbenchNodeName: 'Local',
      workbenchProject: '/tmp/project',
      workbenchTask: '',
      workbenchSession: '',
      workbenchDraft: '',
      workbenchDraftProject: '',
      workbenchPage: 'dashboard',
      workbenchTitle: 'Draft subject',
      workbenchDefaultDraft: '/assistant?wb_project=/tmp/project&wb_draft=1234567890abcdef12345678',
      workbenchGitBranch: 'main',
      workbenchStartingCommit: 'abc123',
      workbenchHistoryScopePending: 'true',
    },
    git: {diff: undefined, head: 'main', scope: '/?project=%2Ftmp%2Fproject', target: 'ssh'},
    projectsLoading: undefined,
    historyEmpty: undefined,
    accent: 'blue',
    tabsMarked: '["task-1",[]]',
    lists: [
      {name: 'items', count: 3, head: 'task-1', tail: 'task-3'},
      {name: 'projects', count: 2, head: '/tmp/a', tail: '/tmp/project'},
    ],
    ...overrides,
  };
}

// A fresh object graph with the same content (JSON drops `undefined` values,
// which the signature normalises away — that is part of the contract).
function copy(state) {
  return JSON.parse(JSON.stringify(state));
}

test('the very first run always sweeps — nothing has been applied yet', () => {
  assert.equal(workbenchSyncNeeded(cleanState(), undefined), true);
  assert.equal(workbenchSyncNeeded({}, undefined), true);
  // An omitted remembered state is the same case.
  assert.equal(workbenchSyncNeeded(cleanState()), true);
});

test('identical inputs decide identically — repeated patches cost no sweep', () => {
  const state = cleanState();
  assert.equal(workbenchSyncNeeded(state, state), false);
  assert.equal(workbenchSyncNeeded(state, copy(state)), false);
  assert.equal(workbenchSyncNeeded(copy(state), state), false);
  // Key order is not part of the signature.
  const reordered = cleanState();
  reordered.dataset = {
    workbenchHistoryScopePending: 'true',
    workbenchStartingCommit: 'abc123',
    workbenchGitBranch: 'main',
    workbenchPage: 'dashboard',
    workbenchDraftProject: '',
    workbenchDraft: '',
    workbenchSession: '',
    workbenchTask: '',
    workbenchProject: '/tmp/project',
    workbenchTitle: state.dataset.workbenchTitle,
    workbenchDefaultDraft: state.dataset.workbenchDefaultDraft,
    workbenchNodeName: 'Local',
    workbenchNode: 'local',
  };
  assert.equal(workbenchSyncNeeded(reordered, state), false);
  // A missing field and an empty one are the same input.
  delete reordered.dataset.workbenchTask;
  assert.equal(workbenchSyncNeeded(reordered, state), false);
});

test('every captured dataset field is a signal (navigation must still sweep)', () => {
  const base = cleanState();
  for (const key of Object.keys(base.dataset)) {
    const changed = cleanState();
    changed.dataset = {...base.dataset, [key]: `${base.dataset[key]}-changed`};
    assert.equal(workbenchSyncNeeded(changed, base), true, `${key} change must sweep`);
    const cleared = cleanState();
    cleared.dataset = {...base.dataset};
    delete cleared.dataset[key];
    if (base.dataset[key] !== '') {
      assert.equal(workbenchSyncNeeded(cleared, base), true, `${key} removal must sweep`);
    }
  }
});

test('the Git pane inputs are signals — the diff tab, its label and its refresh scope', () => {
  const base = cleanState();
  for (const [key, value] of [['diff', 'Fix login'], ['head', 'feature-x'], ['scope', '/?project=%2Fother'], ['target', 'local']]) {
    assert.equal(
      workbenchSyncNeeded(cleanState({git: {...base.git, [key]: value}}), base),
      true,
      `git.${key} change must sweep`
    );
  }
  // A diff OPENING (undefined → title) is the case that creates the diff tab.
  assert.equal(workbenchSyncNeeded(cleanState({git: {...base.git, diff: 'Fix login'}}), base), true);
  assert.equal(workbenchSyncNeeded(base, cleanState({git: {...base.git, diff: 'Fix login'}})), true);
});

test('the accent marker is a signal — a re-render that drops or reverts it is dirty', () => {
  const base = cleanState();
  assert.equal(workbenchSyncNeeded(cleanState({accent: 'emerald'}), base), true);
  // morphdom reset / re-rendered layout: the JS-applied value is gone.
  assert.equal(workbenchSyncNeeded(cleanState({accent: undefined}), base), true);
  assert.equal(workbenchSyncNeeded(base, cleanState({accent: undefined})), true);
  // Both stripped is stable again (nothing to re-apply in either patch).
  assert.equal(
    workbenchSyncNeeded(cleanState({accent: undefined}), cleanState({accent: undefined})),
    false
  );
});

test('a re-created tab rail (its JS marker gone) is dirty', () => {
  const base = cleanState();
  assert.equal(workbenchSyncNeeded(cleanState({tabsMarked: undefined}), base), true);
  assert.equal(workbenchSyncNeeded(cleanState({tabsMarked: '["task-2",[]]'}), base), true);
});

test('the list shapes are signals — count, head, tail and which list', () => {
  const base = cleanState();
  const items = base.lists[0];
  // Replace ONE list in an otherwise identical pair.
  const withItems = (next) => cleanState({lists: [next, base.lists[1]]});
  assert.equal(workbenchSyncNeeded(withItems({...items, count: 4}), base), true);
  assert.equal(workbenchSyncNeeded(withItems({...items, head: 'task-0'}), base), true);
  assert.equal(workbenchSyncNeeded(withItems({...items, tail: 'task-9'}), base), true);
  assert.equal(workbenchSyncNeeded(withItems({...items, name: 'projects'}), base), true);
  // A list that appeared, disappeared, or became empty.
  assert.equal(workbenchSyncNeeded(cleanState({lists: [base.lists[1]]}), base), true);
  assert.equal(workbenchSyncNeeded(cleanState({lists: []}), base), true);
  assert.equal(
    workbenchSyncNeeded(withItems({name: 'items', count: 0}), base),
    true
  );
  // A "Load more" button at the tail (no item id) still moves the tail/count.
  assert.equal(workbenchSyncNeeded(withItems({...items, count: 4, tail: undefined}), base), true);
  // The recency-ordered project list: a project mounted at the head.
  const projects = base.lists[1];
  assert.equal(
    workbenchSyncNeeded(cleanState({lists: [items, {...projects, count: 3, head: '/tmp/new'}]}), base),
    true
  );
});

test('the sidebar flags the empty state reads are signals', () => {
  const base = cleanState();
  assert.equal(workbenchSyncNeeded(cleanState({projectsLoading: 'true'}), base), true);
  assert.equal(workbenchSyncNeeded(cleanState({historyEmpty: 'true'}), base), true);
  // Both set on both sides is stable — a re-assert, not a change.
  assert.equal(
    workbenchSyncNeeded(
      cleanState({projectsLoading: 'false', historyEmpty: 'false'}),
      cleanState({projectsLoading: 'false', historyEmpty: 'false'})
    ),
    false
  );
});

test('the probe is total — absent or partial inputs never throw', () => {
  assert.equal(workbenchSyncNeeded(null, cleanState()), false);
  assert.equal(workbenchSyncNeeded(undefined, undefined), false);
  assert.equal(workbenchSyncNeeded({}, {}), false);
  assert.equal(workbenchSyncNeeded({dataset: null, git: null, lists: null}, cleanState()), true);
  assert.equal(workbenchSyncNeeded({dataset: null, git: null, lists: null}, {dataset: null}), false);
  assert.equal(workbenchSyncNeeded(cleanState({lists: 'nope'}), cleanState({lists: 'nope'})), false);
  assert.equal(workbenchSyncNeeded(cleanState({lists: [null]}), cleanState({lists: [null]})), false);
  assert.equal(syncStateSignature(undefined), '');
  assert.equal(typeof syncStateSignature(cleanState()), 'string');
  // Numbers/booleans where strings are expected are normalised, not thrown on.
  assert.equal(workbenchSyncNeeded({dataset: {workbenchTask: 7}}, {dataset: {workbenchTask: '7'}}), false);
});

test('the slice is DOM-free by construction — it ran with no globals at all', () => {
  // `vm.createContext({})` above has no `document`, `window` or `matchMedia`;
  // reaching for one from any exercised path would have thrown a ReferenceError
  // before this point.
  assert.equal(typeof workbenchSyncNeeded, 'function');
  assert.equal(typeof syncStateSignature, 'function');
});

// --- the sidebar project shortcut contract --------------------------------
//
// The shipped hook is driven with hand-built seams (no DOM library): one fake
// row link, one fake `#workbench-project-menu` and one fake settings window.
// What is measured is the hook's own resolution — which row identity the menu
// carries, which element the `settings` action pushes to, and which item a key
// moves to.
const {load} = require('./workbench_test_support.cjs');
const menuModule = load('workbench_menu', '{placeMenu, nextIndex, itemIndexFor, menuTarget}');
const POINT = 'vct:///workspaces/foo';
const fakeDocument = {activeElement: null, addEventListener() {}, removeEventListener() {}};
const {Workbench} = load('workbench', '{Workbench}', {
  ...menuModule,
  // Only the project-menu methods below are driven, so the rail/history mixins
  // the object spreads at definition time stay empty.
  railMethods: {}, historyMethods: {},
  navigationState: () => ({traverse() {}}),
  document: fakeDocument,
  window: {innerWidth: 1000, innerHeight: 800, addEventListener() {}, removeEventListener() {}},
});
function fakeMenu({hidden = true} = {}) {
  const nodes = {
    settings: {matches: '[data-workbench-project-menu-action="settings"]', focus() { fakeDocument.activeElement = this; }},
    open: {matches: '[data-workbench-project-menu-action="open"]', attrs: {},
      setAttribute(name, value) { this.attrs[name] = value; }, focus() { fakeDocument.activeElement = this; }},
  };
  const items = [nodes.settings, nodes.open];
  const el = {
    dataset: {}, hidden, style: {}, width: 200, height: 100,
    querySelector(selector) {
      if (selector === '[data-workbench-project-menu-action="open"]') return nodes.open;
      if (selector === '[role="menuitem"]') return items[0];
      return null;
    },
    querySelectorAll(selector) { return selector === '[role="menuitem"]' ? items : []; },
    getBoundingClientRect() { return {width: el.width, height: el.height, left: 0, top: 0}; },
    contains() { return false; },
  };
  return {el, items, open: nodes.open};
}
function fakeRow(dataset) {
  const link = {
    dataset, focused: 0, clicked: 0,
    href: '/projects?project=' + encodeURIComponent(dataset.workbenchProjectPoint || dataset.workbenchProject),
    focus() { this.focused++; },
    click() { this.clicked++; },
    getAttribute(name) { return name === 'href' ? this.href : null; },
    getBoundingClientRect() { return {left: 40, top: 20, bottom: 44, width: 200, height: 24}; },
  };
  return {dataset, link, querySelector: selector => selector === 'a.workbench-project-link' ? link : null};
}
function projectHook({menu, settings = {isConnected: true, open: false, shown: 0, showModal() { this.shown++; this.open = true; }}} = {}) {
  const pushed = [];
  const hook = Object.assign(Object.create(Workbench), {
    el: {
      querySelector: selector => ({
        '#workbench-project-menu': menu.el,
        '#workbench-project-settings-window': settings,
      }[selector] ?? null),
    },
    pushEventTo(target, event, payload, callback) {
      pushed.push({target, event, payload});
      callback?.();
    },
  });
  fakeDocument.activeElement = null;
  return {hook, pushed, settings};
}
// The pushes are built inside the vm realm, so each payload is copied into a
// local object before a deep comparison (a foreign prototype never deep-equals).
const pushes = pushed => pushed.map(({target, event, payload}) => ({target, event, payload: {...payload}}));
const contextMenuEvent = (row, {x = 980, y = 10} = {}) => ({
  clientX: x, clientY: y, prevented: 0,
  target: {closest: selector => selector === '[data-workbench-project-row]' ? row : null},
  preventDefault() { this.prevented++; },
});
test('a right click on a project row opens the ONE server menu at the cursor with the row identity', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT, workbenchProjectPoint: POINT,
    workbenchProjectName: 'Foo', workbenchNode: 'local'});
  const {hook} = projectHook({menu});
  const event = contextMenuEvent(row);
  hook.projectContextMenu(event);
  assert.equal(event.prevented, 1, 'the native menu is suppressed on a project row');
  assert.equal(menu.el.hidden, false, 'the server-rendered menu is only unhidden, never re-rendered');
  assert.equal(menu.el.dataset.workbenchProject, POINT);
  assert.equal(menu.el.dataset.workbenchProjectPoint, POINT);
  assert.equal(menu.el.dataset.workbenchProjectName, 'Foo');
  assert.equal(menu.el.dataset.workbenchProjectNode, 'local');
  assert.equal(menu.open.attrs.href, row.link.href, 'the open item points at the row destination');
  // 980 + 200 + 8 overflows 1000 → flipped to the cursor's left, inside the margin.
  assert.deepEqual([menu.el.style.left, menu.el.style.top], ['780px', '10px']);
});
test('an editable target inside a row keeps the native menu', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT});
  const {hook} = projectHook({menu});
  const event = {
    clientX: 10, clientY: 10, prevented: 0,
    target: {closest: selector => selector.includes('contenteditable') ? {} : row},
    preventDefault() { this.prevented++; },
  };
  hook.projectContextMenu(event);
  assert.equal(event.prevented, 0);
  assert.equal(menu.el.hidden, true);
});
test('a settings trigger pushes {mode: "settings", point} to the workspace settings dialog and shows its window', () => {
  const menu = fakeMenu();
  const {hook, pushed, settings} = projectHook({menu});
  hook.openProjectWindow({dataset: {workbenchProjectWindow: 'settings', workbenchProjectPoint: POINT}, closest: () => null});
  assert.deepEqual(pushes(pushed), [{target: '#workspace-settings-dialog', event: 'prepare', payload: {mode: 'settings', point: POINT}}]);
  assert.equal(settings.shown, 1, 'the settings window opens only after the push callback');
  assert.equal(settings.open, true);
  // A second prepare on an already-open window must not call showModal again.
  hook.openProjectWindow({dataset: {workbenchProjectWindow: 'settings', workbenchProjectPoint: POINT}, closest: () => null});
  assert.equal(settings.shown, 1);
  assert.equal(pushed.length, 2);
});
test('the settings push tolerates a missing settings window', () => {
  const menu = fakeMenu();
  const pushed = [];
  const hook = Object.assign(Object.create(Workbench), {
    el: {querySelector: selector => selector === '#workbench-project-menu' ? menu.el : null},
    pushEventTo(target, event, payload, callback) { pushed.push({target, event, payload}); callback?.(); },
  });
  assert.doesNotThrow(() =>
    hook.openProjectWindow({dataset: {workbenchProjectWindow: 'settings', workbenchProjectPoint: POINT}, closest: () => null}));
  assert.deepEqual({...pushed[0].payload}, {mode: 'settings', point: POINT});
});
test('the menu settings item reuses the resolved point and dismisses the menu', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT, workbenchProjectPoint: POINT,
    workbenchProjectName: 'Foo', workbenchNode: 'local'});
  const {hook, pushed, settings} = projectHook({menu});
  hook.openProjectMenu(row, {x: 10, y: 10});
  hook.activateProjectMenuItem('settings');
  assert.deepEqual(pushes(pushed), [{target: '#workspace-settings-dialog', event: 'prepare',
    payload: {mode: 'settings', point: POINT}}]);
  assert.equal(settings.shown, 1);
  assert.equal(menu.el.hidden, true);
});
test('the open item navigates through the row anchor alone and pushes nothing', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT, workbenchProjectPoint: POINT});
  const {hook, pushed} = projectHook({menu});
  hook.openProjectMenu(row, {x: 10, y: 10});
  hook.activateProjectMenuItem('open');
  assert.equal(row.link.clicked, 1, 'the row anchor is the ONE navigation owner');
  assert.deepEqual(pushed, []);
  assert.equal(menu.el.hidden, true);
});
test('a hidden menu is a no-op for open, close and key handling', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT});
  const {hook} = projectHook({menu});
  // No menu node at all: every path stays silent.
  const {hook: bare} = projectHook({menu: {el: null}});
  assert.doesNotThrow(() => bare.openProjectMenu(row, {x: 0, y: 0}));
  assert.doesNotThrow(() => bare.closeProjectMenu());
  assert.doesNotThrow(() => bare.activateProjectMenuItem('settings'));
  // A HIDDEN menu closes as a no-op and keeps its row reference untouched.
  hook.openProjectMenu(row, {x: 0, y: 0});
  hook.closeProjectMenu();
  hook.closeProjectMenu();
  assert.equal(menu.el.hidden, true);
});
test('Escape closes the menu and restores focus to the row link', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT, workbenchProjectPoint: POINT});
  const {hook} = projectHook({menu});
  hook.openProjectMenu(row, {x: 10, y: 10});
  const event = {key: 'Escape', prevented: 0, preventDefault() { this.prevented++; }};
  assert.equal(hook.projectMenuKey(event), true);
  assert.equal(event.prevented, 1);
  assert.equal(menu.el.hidden, true);
  assert.equal(row.link.focused, 1);
});
test('arrow keys wrap, Home/End jump and Enter is left to the native control', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT, workbenchProjectPoint: POINT});
  const {hook} = projectHook({menu});
  hook.openProjectMenu(row, {x: 10, y: 10});
  const key = name => ({key: name, prevented: 0, preventDefault() { this.prevented++; }});
  const press = name => {
    const event = key(name);
    const handled = hook.projectMenuKey(event);
    return {handled, prevented: event.prevented, at: menu.items.indexOf(fakeDocument.activeElement)};
  };
  // Opening focuses the first item.
  assert.equal(menu.items.indexOf(fakeDocument.activeElement), 0);
  assert.deepEqual(press('ArrowDown'), {handled: true, prevented: 1, at: 1});
  assert.deepEqual(press('ArrowDown'), {handled: true, prevented: 1, at: 0}, 'the last item wraps to the first');
  assert.deepEqual(press('ArrowUp'), {handled: true, prevented: 1, at: 1}, 'the first item wraps to the last');
  assert.deepEqual(press('Home'), {handled: true, prevented: 1, at: 0});
  assert.deepEqual(press('End'), {handled: true, prevented: 1, at: 1});
  assert.deepEqual(press('Enter'), {handled: false, prevented: 0, at: 1}, 'Enter activates the real button');
  assert.deepEqual(press('Tab'), {handled: false, prevented: 0, at: 1}, 'Tab keeps its native focus move…');
  assert.equal(menu.el.hidden, true, '…and still dismisses the menu');
});
test('the keyboard context-menu gesture opens the menu at the focused row link', () => {
  const menu = fakeMenu();
  const row = fakeRow({workbenchProject: POINT, workbenchProjectPoint: POINT});
  const {hook} = projectHook({menu});
  const event = (key, shiftKey = false) => ({
    key, shiftKey, prevented: 0,
    target: {closest: selector => selector === '[data-workbench-project-row]' ? row : null},
    preventDefault() { this.prevented++; },
  });
  const shiftF10 = event('F10', true);
  assert.equal(hook.projectMenuKey(shiftF10), true);
  assert.equal(shiftF10.prevented, 1);
  assert.equal(menu.el.hidden, false);
  hook.closeProjectMenu();
  const plainF10 = event('F10');
  assert.equal(hook.projectMenuKey(plainF10), false, 'plain F10 stays with the browser');
  assert.equal(menu.el.hidden, true);
  assert.equal(hook.projectMenuKey(event('ContextMenu')), true);
  assert.equal(menu.el.hidden, false);
});
test('the contextmenu listener is delegated on the shell and removed on teardown', () => {
  assert.match(src, /this\.el\.addEventListener\("contextmenu", this\.onProjectContextMenu\)/,
    'mounted() must delegate contextmenu on the shell');
  assert.match(src, /this\.el\.removeEventListener\("contextmenu", this\.onProjectContextMenu\)/,
    'destroyed() must drop the contextmenu listener');
  assert.match(src, /this\.onProjectContextMenu = event => this\.projectContextMenu\(event\)/);
  // The menu is the ONE server-rendered node, looked up per use.
  assert.match(src, /return this\.el\.querySelector\("#workbench-project-menu"\)/);
  // Its items are `[role="menuitem"]` rows selected by their action attribute.
  assert.match(src, /const PROJECT_MENU_ITEM = '\[role="menuitem"\]'/);
  assert.match(src, /\[data-workbench-project-menu-action\]/);
});
