const {test} = require('node:test');
const assert = require('node:assert/strict');
const {load, store, helpers, url, taskKey, DRAFT, OVERVIEW, timers} = require('./workbench_test_support.cjs');
const PAGE_MARKER = '[data-workbench-page]';

function fixture({initial = OVERVIEW, defaultDraft, tabs = [], widths, historyOpen = false} = {}) {
  let actual = url(initial);
  const widthKey = 'genesis-workbench.sidebar-widths';
  const local = new Map(widths && [[widthKey, JSON.stringify(widths)]]);
  const historyKey = 'genesis-workbench.history', gitKey = 'genesis-workbench.git';
  const session = new Map([[historyKey, JSON.stringify(historyOpen)]]);
  const storage = map => ({getItem: key => map.get(key), setItem: (key, value) => map.set(key, value)});
  const responsive = matches => {
    const listeners = new Set();
    return {matches, addEventListener(_, fn) { listeners.add(fn); }, removeEventListener(_, fn) { listeners.delete(fn); },
      notify() { for (const fn of listeners) fn({matches: this.matches}); }};
  };
  const media = responsive(true), mobileViewport = responsive(false);
  const trace = [];
  const getWidths = layout => ['left', 'right'].map(side => layout.style.getPropertyValue(`--workbench-${side}-width`));
  let activeLayout;
  const geometry = part => trace.push(['geometry', part, ...getWidths(activeLayout)]);
  const observed = new Set(), resizes = new Set();
  class ResizeObserver {
    constructor(callback) { this.callback = callback; this.targets = new Set(); resizes.add(this); }
    observe(el) { this.targets.add(el); observed.add(el); }
    unobserve(el) { this.targets.delete(el); observed.delete(el); }
    disconnect() { for (const el of this.targets) this.unobserve(el); resizes.delete(this); }
  }
  const pageObservers = new Map();
  class MutationObserver {
    constructor(callback) { this.callback = callback; }
    observe(target, options) {
      this.target = target;
      this.options = options;
      pageObservers.set(target, this);
    }
    disconnect() { pageObservers.delete(this.target); }
  }
  const location = new Proxy({}, {get(_, key) { return actual[key]; }});
  const clock = timers(), microtasks = [], frames = [], navigated = [], navigationModes = [], listeners = new Map();
  const window = {innerWidth: 1600, addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name), matchMedia: () => mobileViewport};
  const document = Object.assign(new EventTarget(), {createElement: tag => element(tag)});
  document.body = document.activeElement = element('body');
  function element(tag) {
    const listeners = new Map();
    const el = {
      tag, dataset: {}, children: [], attrs: {}, isConnected: true, inert: false,
      classList: {
        toggle(name, value) { el[name] = value; },
        contains(name) { return Boolean(el[name]); },
        add(...names) { for (const name of names) el[name] = true; },
        remove(...names) { for (const name of names) el[name] = false; },
      },
      setAttribute(name, value) { this.attrs[name] = value; },
      removeAttribute(name) { delete this.attrs[name]; },
      getAttribute(name) { return this.attrs[name] ?? this[name]; },
      hasAttribute(name) { return Object.hasOwn(this.attrs, name); },
      toggleAttribute(name, show) { if (show) this.attrs[name] = ''; else delete this.attrs[name]; },
      addEventListener(type, fn) { listeners.set(type, fn); },
      removeEventListener(type, fn) { if (listeners.get(type) === fn) listeners.delete(type); },
      dispatchEvent(event) { listeners.get(event.type)?.(event); },
      scrollIntoView() { if (activeLayout) geometry('current tab scroll'); },
      contains(node) { return this.children.some(child => child === node || child.contains(node)); },
      append(...children) {
        this.children.push(...children);
        for (const child of children) child.parentElement = this;
      },
      replaceChildren(...children) { this.children = []; this.append(...children); },
      querySelector(selector) {
        if (selector === 'a.workbench-tab-link') return this.children.find(child => child.tag === 'a');
        if (selector === '.is-current') return this.children.find(child => child['is-current']);
        return null;
      },
      focus() {
        for (let node = this; node; node = node.parentElement) if (node.inert) return;
        document.activeElement = this;
      },
      matches(selector) {
        return selector === PAGE_MARKER ? Object.hasOwn(this.dataset, 'workbenchPage') : `${tag}.${this.className}` === selector;
      },
      click() {
        navigated.push(this.href);
        navigationModes.push(this.dataset.phxLink);
        emit('phx:page-loading-start', {kind: this.dataset.phxLink, to: this.href});
      },
      remove() {},
    };
    return el;
  }
  const globals = {location, document, queueMicrotask: fn => microtasks.push(fn)};
  const rail = load('workbench_rail', '{railMethods, link, TAB_KEY}', {...store, ...helpers, ...globals});
  if (tabs.length) session.set(rail.TAB_KEY, JSON.stringify(tabs));
  const historyMethods = load('workbench_history', 'historyMethods', {...globals, Event});
  const localStorage = storage(local);
  const sidebarHook = load('sidebar_collapse', 'SidebarCollapse', {window, document, localStorage, Event});
  const page = load('workbench_page', '{readWorkbenchPage, createWorkbenchPageBridge, workbenchPageInputs, dockSignatureInputs, draftSignatureInputs}', {MutationObserver});
  const windows = load('workbench_windows', '{windowMethods, forwardSettingsEscape}', {
    ...globals, ...helpers, window, closeAnimated: dialog => dialog.close(),
  });
  let preview;
  const api = load('workbench', '{Workbench, navigation, attach: hook => { mountedWorkbench = hook; bindNavigation() }}', {
    ...rail, ...helpers, ...page, ...windows, ...globals, historyMethods, safeHrefBase: store.safeHref, sameScope: store.sameScope,
    PROJECT_SETTINGS_PATH: store.PROJECT_SETTINGS_PATH,
    projectPreview: {forget() {}, remember() {}, release() {},
      show(_layout, tab, onTimeout) {
        preview = tab;
        const timer = clock.setTimeout(() => { clock.clearTimeout(timer); preview = null; onTimeout(); });
      },
      sync() { if (activeLayout) geometry('preview'); return preview; },
      reposition() { geometry('preview reposition'); }},
    createPanelHost: () => ({apply(panel, open, animate) {
      geometry(animate ? 'panel sync' : 'panel seed');
      panel.hidden = !open;
      panel.dataset.panelState = open ? 'open' : 'closed';
    }, destroy() {}}),
    matchMedia: query => query.includes('1280px') ? media : {matches: false},
    initialPanelState: open => open, PANEL_OPEN: true,
    localStorage: storage(local), sessionStorage: storage(session), ResizeObserver, Event,
    getComputedStyle: () => ({direction: 'ltr'}),
    closeTabIn: store.closeTab, restoreTabs: store.restore,
    navigationState: () => helpers.navigationState({setTimer: clock.setTimeout, clearTimer: clock.clearTimeout}),
    requestAnimationFrame: fn => frames.push(fn),
    performance: {getEntriesByType: () => []},
    window,
  });
  function emit(name, detail) { listeners.get(name)?.({detail}); }
  const tabRail = element('div');
  const overflow = element('details');
  const list = element('div');
  const historyRows = [];
  function addHistory(kind, id, href) {
    const row = element('div');
    const anchor = element('a');
    Object.assign(row.dataset, {workbenchItem: kind, itemId: id});
    row.append(anchor);
    row.querySelector = () => anchor;
    anchor.href = href;
    anchor.matches = selector => selector === 'a[data-workbench-open]';
    anchor.closest = selector => ({'button, a': anchor, '[data-workbench-item]': row}[selector]);
    historyRows.push(row);
    return {row, anchor, click(overrides = {}) { hook.click({button: 0, target: anchor, detail: 1, ...overrides}); }};
  }
  const {anchor: history} = addHistory('task', 'task-1', '/tasks?task=task-1');
  const hook = Object.assign(Object.create(api.Workbench), {
    el: {
      ...element('div'),
      dataset: {workbenchPage: 'dashboard', workbenchProject: '/repo', workbenchDefaultDraft: defaultDraft},
      querySelector(selector) {
        return {'#workbench-tabs': tabRail, '#workbench-tabs-overflow': overflow, '#workbench-tabs-overflow-list': list}[selector];
      },
      querySelectorAll() { return [...tabRail.children, ...list.children]; },
      contains(row) { return historyRows.includes(row); },
      addEventListener() {},
      append() {},
    },
    node: '', project: '/repo', tabs: store.restore(tabs), navigation: api.navigation,
    rows: historyRows,
    syncSidebarWidths() {}, // The route-only fixture does not mount width state.
    syncState() {},
    focusTab(key) { this.focused = key; },
    onNavigation() {
      this.captureTab(); this.renderTabs(); this.renderHistory(); this.settleActivation(); this.maybeOpenDefaultDraft();
    },
  });
  // LiveView supplies `handleEvent`; the fixture only has to let `mounted()` run.
  hook.handleEvent = () => {};
  hook.mountHistory();
  api.attach(hook);

  function mount(page, options = {}) {
    const layout = element('div'), panel = element('aside'), center = element('div');
    const chrome = options.detached ? element('div') : layout;
    const pageHost = options.detached ? element('div') : layout;
    const detached = chrome !== layout;
    if (detached) {
      chrome.id = 'workbench-chrome';
      chrome.closest = selector => selector === '#app-layout' ? layout : null;
      layout.append(pageHost, chrome);
    }
    Object.assign(layout.dataset, {workbenchProject: '/repo', workbenchPage: page, workbenchTask: 'task-1',
      workbenchAccentDefault: 'blue', ...options.dataset});
    panel.hidden = true;
    const inline = new Map();
    layout.style = {
      getPropertyValue: name => inline.get(name) ?? '',
      setProperty(name, value) { trace.push(['style', name, value]); inline.set(name, value); },
      removeProperty(name) { inline.delete(name); },
    };
    Object.defineProperty(layout, 'clientWidth', {get() {
      assert.fail('width restoration must not force layout on the shell');
    }});
    const nodes = new Map([['#workbench-history', panel], ['.workbench-center', center]]);
    const addHandle = side => {
      const handle = element('div');
      handle.dataset.workbenchResize = side;
      handle.closest = () => handle;
      handle.setPointerCapture = () => {};
      handle.setAttribute = (name, value) => { trace.push(['attr', side, name, value]); handle.attrs[name] = value; };
      nodes.set(`#workbench-${side}-resize`, handle);
      return handle;
    };
    const addOverflow = () => {
      const control = Object.assign(element('details'), {hidden: true, open: false});
      nodes.set('#workbench-tabs-overflow', control);
      return control;
    };
    const addRail = () => {
      const rail = Object.assign(element('div'), {extent: 800});
      Object.defineProperties(rail, {
        scrollWidth: {get() { geometry('overflow'); return rail.extent; }},
        clientWidth: {get() {
          const [left, right] = getWidths(layout).map(parseFloat);
          return window.innerWidth - left - (media.matches && !panel.hidden ? right : 0);
        }},
      });
      nodes.set('#workbench-tabs', rail);
      return rail;
    };
    chrome.querySelector = selector => nodes.get(selector);
    chrome.querySelectorAll = () => [];
    if (detached) layout.querySelector = selector => selector === '#workbench-page-host' ? pageHost : nodes.get(selector);
    function putPage(dataset, {notify = true, wrapped = false, parts = {}} = {}) {
      const page = dataset && Object.assign(element('section'), {dataset: {...dataset}});
      const added = (wrapped || detached) && page ? element('div') : page;
      if (page && detached) {
        page.id = 'workbench-page';
        page.querySelector = selector => parts[selector];
        page.append(...Object.values(parts));
      }
      if (added && added !== page) added.append(page);
      const removedNodes = pageHost.children;
      pageHost.replaceChildren(...(added ? [added] : []));
      if (detached) {
        pageHost.querySelector = selector => selector === '#workbench-page' + PAGE_MARKER ? page : null;
        for (const removed of removedNodes) disconnect(removed);
      } else if (page) nodes.set(PAGE_MARKER, page);
      else nodes.delete(PAGE_MARKER);
      if (notify) mutate([{type: 'childList', target: pageHost, removedNodes, addedNodes: pageHost.children}]);
      return page;
    }
    function disconnect(node) {
      node.isConnected = false;
      for (const child of node.children) disconnect(child);
    }
    function mutate(records) {
      const observer = pageObservers.get(pageHost);
      if (!observer) return;
      const matching = records.filter(record => (record.target === pageHost || pageHost.contains(record.target)) &&
        (record.type === 'childList' || observer.options.attributeFilter.includes(record.attributeName)));
      if (matching.length) observer.callback(matching);
    }
    putPage(options.pageData, {notify: false});
    // History events delegate in the capture phase, including non-bubbling scroll.
    const captured = new Map(), delegated = new Map();
    layout.addEventListener = (type, fn, capture) => {
      (capture ? captured : delegated).set(type, fn);
    };
    layout.removeEventListener = (type, fn, capture) => {
      const listeners = capture ? captured : delegated;
      if (listeners.get(type) === fn) listeners.delete(type);
    };
    layout.dispatchEvent = event => delegated.get(event.type)?.(event);
    const historyContent = Object.assign(element('section'), {style: {visibility: ''}});
    panel.append(historyContent);
    nodes.set('#workbench-history-content', historyContent);
    const fallback = element('button');
    nodes.set('#workbench-create-toggle', fallback);
    const panelButton = (name, data = {}) => Object.assign(element('button'), {
      id: name, dataset: data, closest(selector) { return selector === 'button, a' ? this : null; },
      matches(selector) { return selector === 'button[data-workbench-settings]' && 'workbenchSettings' in data; },
    });
    nodes.set('#workbench-history-overlay', panelButton('workbench-history-overlay'));
    function dialog() {
      const node = element('dialog');
      const events = new Map();
      node.open = false;
      node.addEventListener = (type, listener) => events.set(type, listener);
      node.removeEventListener = type => events.delete(type);
      node.showModal = () => { node.open = true; node.focus(); };
      node.close = () => { node.open = false; events.get('close')?.(); };
      return node;
    }
    const settings = {};
    if (options.settings) {
      settings.settingsWindow = dialog();
      settings.settingsFrame = Object.assign(element('iframe'), {contentWindow: {}});
      settings.settingsFrame.removeAttribute = name => delete settings.settingsFrame[name];
      settings.settingsButton = panelButton('workbench-settings', {workbenchSettings: '/settings/window'});
      nodes.set('#workbench-settings-window', settings.settingsWindow);
      nodes.set('#workbench-settings-frame', settings.settingsFrame);
    }
    const toggle = panelButton('workbench-history-toggle');
    const historyClose = panelButton('', {workbenchCloseHistory: ''});
    panel.append(historyClose);
    nodes.set('#workbench-history-toggle', toggle);
    nodes.set('[data-workbench-close-history]', historyClose);
    const gitUI = {};
    if (options.git) {
      const git = Object.assign(element('aside'), {hidden: true});
      const gitToggle = panelButton('workbench-git-toggle');
      const gitClose = panelButton('', {workbenchCloseGit: ''});
      git.append(gitClose);
      nodes.set('#workbench-git', git);
      nodes.set('#workbench-git-toggle', gitToggle);
      nodes.set('[data-workbench-close-git]', gitClose);
      Object.assign(gitUI, {git, gitToggle, gitClose});
    }
    function mountSidebar() {
      const sidebar = element('aside'), main = element('div');
      const hamburger = panelButton('sidebar-mobile-toggle');
      const sidebarClose = panelButton('sidebar-mobile-close');
      const overlay = panelButton('sidebar-overlay');
      sidebar.querySelector = selector => selector === '#sidebar-mobile-close' ? sidebarClose : null;
      sidebar.querySelectorAll = () => [];
      sidebar.closest = selector => selector === '#app-layout' ? layout : null;
      sidebar.append(sidebarClose);
      center.append(toggle, fallback, ...(gitUI.gitToggle ? [gitUI.gitToggle] : []));
      main.append(center, panel, ...(gitUI.git ? [gitUI.git] : []));
      chrome.append(sidebar, hamburger, overlay, main);
      nodes.set('#sidebar', sidebar);
      nodes.set('#sidebar-mobile-close', sidebarClose);
      nodes.set('.workbench-main', main);
      document.getElementById = id => ({'sidebar-mobile-toggle': hamburger, 'sidebar-overlay': overlay})[id];
      document.querySelector = () => null;
      const mobile = Object.assign(Object.create(sidebarHook), {el: sidebar});
      mobile.mounted();
      return {mobile, sidebar, main, hamburger, sidebarClose, sidebarOverlay: overlay};
    }
    function putRows({top = 0, max = 1000, loading = false, more = false,
      filter = '/repo', status = '', query = '', kind = 'tasks'} = {}) {
      const form = Object.assign(element('form'), {elements: {
        project: {value: filter}, status: {value: status}, query: {value: query},
      }});
      const kindPicker = element('div');
      kindPicker.dataset.historyKind = kind;
      form.querySelector = () => kindPicker;
      const rows = Object.assign(element('div'), {clientHeight: 400, scrollHeight: 400 + max, scrollTop: top});
      rows.dataset.loading = String(loading);
      const moreButton = element('button');
      rows.closest = selector => selector === '#workbench-history-rows' ? rows : null;
      moreButton.closest = selector => ({'#workbench-history-rows': rows, '[data-workbench-more]': moreButton}[selector]);
      rows.querySelector = selector => selector === '[data-workbench-more]' && moreButton.present ? moreButton : null;
      moreButton.present = more;
      historyContent.replaceChildren(form, rows);
      historyContent.querySelector = selector => nodes.get(selector);
      nodes.set('#workbench-history-filters', form);
      nodes.set('#workbench-history-rows', rows);
      return {rows, form, moreButton};
    }
    function clearRows() {
      historyContent.replaceChildren();
      nodes.delete('#workbench-history-filters');
      nodes.delete('#workbench-history-rows');
    }
    const entries = options.rows ? putRows(options.rows) : {};
    const rail = addRail(), control = addOverflow(), left = addHandle('left'), right = addHandle('right');
    const overflowList = element('div');
    nodes.set('#workbench-tabs-overflow-list', overflowList);
    activeLayout = layout;
    // LiveView always hands a hook the server-push surface; the harness supplies
    // the same shape the sibling hook tests use so `mounted()` runs unmodified.
    const pushed = [], events = [], replies = [];
    const handlers = new Map();
    const copy = value => (value === undefined ? value : JSON.parse(JSON.stringify(value)));
    const live = Object.assign(Object.create(api.Workbench), {
      el: chrome,
      pushEvent(name, payload) { pushed.push({name, payload: copy(payload)}); },
      pushEventTo(target, name, payload, reply) {
        pushed.push({target, name, payload: copy(payload)});
        if (reply) replies.push(reply);
      },
      handleEvent(name, fn) {
        if (!handlers.has(name)) handlers.set(name, new Set());
        handlers.get(name).add(fn);
        const ref = {name, fn};
        events.push(ref);
        return ref;
      },
      removeHandleEvent(ref) { handlers.get(ref.name)?.delete(ref.fn); },
    });
    live.mounted();
    return {live, layout, chrome, pageHost, rail, control, left, right, panel, center, inline,
      addOverflow, addHandle, addRail, historyContent, toggle, historyClose, fallback, overflowList,
      overlay: nodes.get('#workbench-history-overlay'), nodes, dialog, panelButton, ...settings,
      putRows, clearRows, putPage, mutate, mountSidebar, ...entries, ...gitUI, captured, pushed, events, replies,
      observer: () => pageObservers.get(pageHost),
      section(target, fields = {}) { delegated.get('workbench:section')?.({target, ...fields}); },
      dispatchPush(name, payload) { for (const fn of handlers.get(name) || []) fn(payload); },
      delegate(type, target, fields) { delegated.get(type)?.({type, target, ...fields}); },
      escape(target) {
        const event = Object.assign(new Event('keydown', {cancelable: true}), {key: 'Escape'});
        Object.defineProperty(event, 'target', {value: target});
        layout.dispatchEvent(event);
        document.dispatchEvent(event);
        return event.defaultPrevented;
      },
      event(type, target, fields) { captured.get(type)?.({type, target, ...fields}); }};
  }

  return {hook, document, tabRail, list, history, addHistory, navigated, navigationModes, frames, emit, expire: clock.expire,
    at(path) { actual = url(path); },
    message(event) { listeners.get('message')?.(event); },
    flush() { while (microtasks.length) microtasks.shift()(); },
    mount, element, trace, observed, measure: () => [...resizes].at(-1)?.callback(), getWidths,
    viewport(width, wide = media.matches) {
      window.innerWidth = width;
      media.matches = wide;
      mobileViewport.matches = width < 1024;
    },
    changeBreakpoint(width, wide) {
      const wasMobile = mobileViewport.matches;
      this.viewport(width, wide);
      emit('resize');
      media.notify();
      if (wasMobile !== mobileViewport.matches) mobileViewport.notify();
    },
    storedDocks: () => [session.get(historyKey), session.get(gitKey)],
    storedWidths: () => JSON.parse(local.get(widthKey)),
  };
}

const saved = (kind, id, href) => ({kind, id, href, title: id || kind, projectPath: '/repo'});

test('rail and overflow publish grouped markers; pending row is busy, not current', () => {
  const task = '/tasks?task=task-1&status=running';
  const {hook, tabRail, list, emit} = fixture({tabs: [saved('draft', 'draft', DRAFT), saved('task', 'task-1', task),
    saved('project', '', OVERVIEW + '&wb_task=1')]});
  hook.renderTabs();
  hook.renderOverflowTabs();
  for (const parent of [tabRail, list]) {
    assert.deepEqual(parent.children.map(el => el.dataset.tabGroup), ['project', 'task', 'chat']);
    assert.deepEqual(parent.children.map(el => el.dataset.tabGroupStart), [undefined, 'true', 'true']);
  }
  const row = tabRail.children[1], anchor = row.children[0];
  anchor.closest = selector => selector === 'button, a' ? anchor : selector === '[data-tab-key]' ? row : null;
  const event = {button: 0, target: anchor, detail: 0};
  hook.click({...event, ctrlKey: true});
  assert.equal(row.dataset.tabPending, undefined);
  hook.click(event);
  assert.equal(row.dataset.tabPending, 'true');
  assert.equal(anchor.attrs['aria-busy'], 'true');
  assert.equal(anchor.attrs['aria-current'], undefined);
  assert.equal(list.children[1].dataset.tabPending, 'true');
  emit('phx:page-loading-stop', {kind: 'redirect', to: task});
  assert.equal(anchor.attrs['aria-busy'], 'true');
});

test('round-tripping a review commit and Back updates one rail tab and history item, not its key', () => {
  const initial = '/tasks?task=task-1&status=running';
  const commit = '/review/task-1/commit/abcd#context';
  const {hook, at, emit, frames, history, tabRail} = fixture({initial});
  Object.assign(hook.el.dataset, {workbenchPage: 'tasks', workbenchTask: 'task-1'});
  hook.onNavigation();
  const key = taskKey('task-1');
  hook.indicateActivation(commit, key, true);
  emit('phx:page-loading-start', {kind: 'redirect', to: commit});
  emit('phx:page-loading-stop', {kind: 'redirect', to: commit});
  assert.equal(hook.tabs[0].href, initial);
  assert.equal(frames.length, 0);
  hook.el.dataset.workbenchPage = 'review';
  hook.onNavigation(); // DOM arrived before the browser reached the new URL
  assert.equal(hook.tabs[0].href, initial);
  at(commit);
  emit('phx:navigate', {href: commit});
  assert.equal(hook.tabs.length, 1);
  assert.equal(hook.tabs[0].href, commit);
  assert.equal(tabRail.children[0].children[0].href, commit);
  assert.equal(hook.currentTab, key);
  assert.equal(history.attrs['aria-current'], 'page');
  assert.equal(frames.length, 1);
  at(initial);
  emit('popstate');
  emit('phx:navigate', {href: initial, pop: true});
  hook.el.dataset.workbenchPage = 'tasks';
  hook.onNavigation();
  frames.shift()();
  assert.equal(hook.focused, undefined, 'a stale frame must not steal focus after Back');
  assert.equal(hook.tabs[0].href, initial);
  assert.equal(hook.currentTab, key);
});

test('Alt+Arrow stays within the rail, makes the destination pending, then focuses it on confirmation', () => {
  const current = '/tasks?task=task-1';
  const next = '/review/task-2/commit/abcd';
  const {hook, document, tabRail, at, emit, frames, navigated} = fixture({initial: current, tabs: [
    saved('task', 'task-1', current), saved('task', 'task-2', next),
  ]});
  Object.assign(hook.el.dataset, {workbenchPage: 'tasks', workbenchTask: 'task-1'});
  hook.onNavigation();
  const anchor = tabRail.children[0].children[0];
  anchor.focus();
  const event = {target: anchor, key: 'ArrowRight', altKey: true,
    preventDefault() { this.defaultPrevented = true; }, stopPropagation() {}};
  anchor.closest = () => null;
  assert.equal(hook.cycleTabWithKey(event), false);
  anchor.closest = selector => selector.startsWith('#workbench-tabs') ? tabRail : null;
  assert.equal(hook.cycleTabWithKey(event), true);
  assert.deepEqual(navigated, [next]);
  assert.equal(tabRail.children[1].dataset.tabPending, 'true');
  assert.equal(tabRail.children[0].children[0].attrs['aria-current'], 'page');
  assert.equal(tabRail.children[1].children[0].attrs['aria-current'], undefined);
  at(next);
  emit('phx:navigate', {href: next}); // layout is still for task-1
  assert.equal(frames.length, 0);
  Object.assign(hook.el.dataset, {workbenchPage: 'review', workbenchTask: 'task-2'});
  hook.onNavigation();
  assert.equal(tabRail.children[1].dataset.tabPending, undefined);
  assert.equal(tabRail.children[1].children[0].attrs['aria-current'], 'page');
  document.activeElement = document.body;
  frames.shift()();
  assert.equal(hook.focused, taskKey('task-2'));
});

test('closing a pending tab survives late start, layout and repeated commits without stealing focus', () => {
  const current = '/tasks?task=task-1&status=running';
  const next = '/review/task-2/commit/abcd#file-1';
  const {hook, at, emit, flush, frames, navigated, addHistory} = fixture({initial: current, tabs: [
    saved('task', 'task-1', current), saved('task', 'task-2', next),
  ]});
  const key = taskKey('task-2');
  Object.assign(hook.el.dataset, {workbenchPage: 'tasks', workbenchTask: 'task-1'});
  hook.onNavigation();
  hook.navigate(next, {key, restoreFocus: true});
  emit('phx:before-navigate', {href: next});
  hook.closeTab(key, true);
  flush(); // The old before-navigate microtask cannot revive the request.
  assert.equal(hook.focused, taskKey('task-1'));
  assert.equal(hook.navigation.pending, null);
  assert.deepEqual(navigated, [next], 'closing a background tab does not change the current route');
  emit('phx:page-loading-start', {kind: 'redirect', to: next});
  assert.equal(hook.navigation.moving, null);
  assert.equal(hook.currentTab, taskKey('task-1'));
  assert.equal(hook.tabs[0].href, current);

  at(next);
  emit('phx:navigate', {href: next}); // URL first, layout later.
  Object.assign(hook.el.dataset, {workbenchPage: 'review', workbenchTask: 'task-2'});
  hook.onNavigation();
  emit('phx:navigate', {href: next});
  assert.equal(hook.currentTab, null);
  assert.equal(hook.tabs.some(tab => tab.key === key), false);
  assert.equal(frames.length, 0);

  addHistory('task', 'task-2', next).click(); // Already on the URL: no navigation events needed.
  assert.equal(hook.currentTab, key);
  assert.equal(hook.tabs.find(tab => tab.key === key).href, next);
});

test('a late closed route cannot settle a newer request for another exact route of the same tab', () => {
  const old = '/review/task-2/commit/abcd#old';
  const next = '/review/task-2/commit/abcd#new';
  const {hook, at, emit, frames, addHistory} = fixture({tabs: [saved('task', 'task-2', old)]});
  const key = taskKey('task-2');
  hook.indicateActivation(old, key, true);
  hook.closeTab(key, false);
  const row = addHistory('task', 'task-2', next);
  row.click();
  Object.assign(hook.el.dataset, {workbenchPage: 'review', workbenchTask: 'task-2'});
  at(old);
  emit('phx:navigate', {href: old});
  assert.equal(hook.navigation.pending.href, next);
  assert.equal(row.row.dataset.tabPending, 'true');
  assert.equal(hook.tabs.length, 0);
  assert.equal(frames.length, 0);
  at(next);
  emit('phx:navigate', {href: next});
  assert.equal(hook.tabs[0].href, next);
  assert.equal(row.row.dataset.tabPending, undefined);
  assert.equal(row.anchor.attrs['aria-current'], 'page');
});

test('only the clicked history row is busy and rapid clicks, patches, timeout and disconnect clean up', () => {
  const current = '/tasks?task=task-1&status=running';
  const {hook, at, emit, history, addHistory, tabRail, expire} = fixture({initial: current});
  Object.assign(hook.el.dataset, {workbenchPage: 'tasks', workbenchTask: 'task-1'});
  hook.onNavigation();
  const task = addHistory('task', 'task-2', '/review/task-2');
  const sibling = addHistory('task', 'task-2', '/review/task-2');
  const chat = addHistory('chat', 'chat-1', '/assistant?session=chat-1');
  const busy = ({row, anchor}, value) => {
    assert.equal(row.dataset.tabPending, value ? 'true' : undefined);
    assert.equal(anchor.attrs['aria-busy'], value ? 'true' : undefined);
    assert.equal(Boolean(anchor['cursor-progress']), value);
  };

  task.click();
  busy(task, true);
  busy(sibling, false);
  assert.equal(tabRail.children.length, 1, 'history feedback does not require a tab');
  assert.equal(history.attrs['aria-current'], 'page');
  assert.equal(task.anchor.attrs['aria-current'], undefined);
  assert.equal(hook.tabs[0].href, current);
  for (const modifier of ['ctrlKey', 'metaKey', 'altKey', 'shiftKey']) chat.click({[modifier]: true});
  chat.click({button: 1});
  busy(chat, false);
  busy(task, true);

  delete task.row.dataset.tabPending;
  delete task.anchor.attrs['aria-busy'];
  hook.updated(); // A patch stripped the client attributes without changing the row.
  busy(task, true);
  chat.click();
  busy(task, false);
  busy(chat, true);
  at('/review/task-2');
  emit('phx:navigate', {href: '/review/task-2'}); // Superseded arrival.
  busy(chat, true);
  assert.equal(chat.anchor.attrs['aria-current'], undefined);
  at(chat.anchor.href);
  Object.assign(hook.el.dataset, {workbenchPage: 'assistant', workbenchTask: '', workbenchSession: 'chat-1'});
  emit('phx:navigate', {href: chat.anchor.href});
  busy(chat, false);
  assert.equal(chat.anchor.attrs['aria-current'], 'page');

  task.click();
  task.anchor.href = '/review/task-2/commit/abcd'; // A reused DOM row now links elsewhere.
  hook.updated();
  busy(task, false);
  task.click();
  expire();
  busy(task, false);
  task.click();
  hook.disconnected();
  busy(task, false);
  assert.equal(hook.navigation.pending, null);
  assert.equal(chat.anchor.attrs['aria-current'], 'page');
});

test('focused Agents replaces the exact destination through review and Back, retaining pinned task metadata', () => {
  const tasks = '/tasks?task=task-1&status=running';
  const agents = '/agents?task=task-1&agent=agent-2#graph';
  const review = '/review/task-1/commit/abcd#diff';
  const savedTask = {...saved('task', 'task-1', tasks), title: 'Task objective', project: 'Named project', location: 'Local'};
  const {hook, at, emit, frames, history, list, tabRail} = fixture({initial: tasks, tabs: [savedTask]});
  Object.assign(hook.el.dataset, {workbenchPage: 'tasks', workbenchTask: 'task-1'});
  hook.projectName = 'repo'; // The project shortcut label is not yet available after remount.
  hook.onNavigation();
  const key = taskKey('task-1');
  hook.indicateActivation(agents, key, true);
  assert.equal(tabRail.children[0].dataset.tabPending, 'true');
  assert.equal(tabRail.children[0].children[0].href, tasks);
  hook.el.dataset.workbenchPage = 'agents';
  hook.project = '';
  hook.projectName = undefined;
  hook.onNavigation();
  assert.equal(hook.tabs[0].href, tasks, 'the early layout cannot overwrite a confirmed destination');
  at(agents);
  emit('phx:navigate', {href: 'https://other.test' + agents});
  assert.equal(hook.navigation.pending.href, agents, 'a matching path on another origin cannot confirm');
  emit('phx:navigate', {href: agents});
  assert.equal(hook.tabs.length, 1);
  assert.equal(hook.tabs[0].key, key);
  assert.equal(hook.tabs[0].projectPath, '/repo');
  assert.equal(hook.tabs[0].project, 'Named project');
  assert.equal(hook.tabs[0].location, 'Local');
  assert.equal(hook.tabs[0].title, 'Task objective');
  assert.equal(hook.tabs[0].preview, false);
  hook.renderOverflowTabs();
  assert.equal(list.children[0].href, agents);
  assert.equal(list.children[0].attrs['aria-current'], 'page');
  assert.equal(list.children[0].attrs['aria-busy'], undefined);
  assert.equal(history.attrs['aria-current'], 'page');

  hook.el.dataset.workbenchPage = 'review';
  at(review);
  emit('phx:navigate', {href: review});
  assert.equal(hook.tabs[0].href, review);
  assert.equal(hook.currentTab, key);
  hook.el.dataset.workbenchPage = 'agents';
  at(agents);
  emit('popstate');
  emit('phx:navigate', {href: agents, pop: true});
  assert.equal(hook.tabs[0].href, agents);
  assert.equal(hook.currentTab, key);
  assert.equal(frames.length, 1);
  frames.shift()();
  assert.equal(hook.focused, undefined, 'the first activation no longer owns focus after Back');

  at('/agents?agent=agent-2');
  hook.el.dataset.workbenchTask = '';
  emit('phx:navigate', {href: '/agents?agent=agent-2'});
  assert.equal(hook.currentTab, null);
  assert.equal(history.attrs['aria-current'], undefined);
  assert.equal(hook.tabs[0].href, agents, 'global inspector never replaces a focused task route');
});

test('a project shortcut restores its focused Agents route and does not navigate away from a local diff on a modifier click', () => {
  const agents = '/agents?node=local&task=task-1&agent=agent-2#graph';
  // A shortcut's identity is the workspace POINT, matching sync()'s
  // `anchor.dataset.workbenchProject === this.project` lookup.
  const workspace = 'vct:///workspaces/foo';
  const {hook, document, at, emit, navigated} = fixture({tabs: [{...saved('task', 'task-1', agents), projectPath: workspace}]});
  hook.project = workspace;
  hook.el.dataset.workbenchProject = workspace;
  const anchor = document.createElement('a');
  anchor.className = 'workbench-project-link';
  anchor.href = OVERVIEW;
  anchor.dataset = {workbenchNode: '', workbenchProject: workspace, workbenchProjectPoint: workspace};
  anchor.closest = selector => selector === 'button, a' ? anchor : null;
  const click = (overrides = {}) => {
    const event = {button: 0, target: anchor, preventDefault() { this.defaultPrevented = true; }, stopPropagation() {}, ...overrides};
    hook.click(event);
    return Boolean(event.defaultPrevented);
  };
  let closed = 0;
  hook.closeGitDiff = () => closed++;
  assert.equal(click({metaKey: true}), false);
  assert.equal(click({button: 1}), false);
  assert.deepEqual(navigated, []);
  assert.equal(click(), true);
  assert.deepEqual(navigated, [agents]);
  at(agents);
  Object.assign(hook.el.dataset, {workbenchPage: 'agents', workbenchTask: 'task-1'});
  emit('phx:navigate', {href: agents});
  hook.gitDiff = 'lib/changed.ex';
  assert.equal(click({ctrlKey: true}), false);
  assert.equal(closed, 0);
  assert.equal(click(), true);
  assert.equal(closed, 1, 'selecting the exact confirmed task route dismisses the local Git diff');
  assert.deepEqual(navigated, [agents]);
  anchor.dataset.workbenchProject = anchor.dataset.workbenchProjectPoint = 'vct:///workspaces/bar';
  anchor.href = '/projects?project=' + encodeURIComponent('vct:///workspaces/bar');
  assert.equal(click(), false, 'an explicit project with no remembered tab follows its own link');
  assert.deepEqual(navigated, [agents]);
});

const workspacePoint = 'vct:///workspaces/shortcut';
const workspaceOverview = '/projects?project=' + encodeURIComponent(workspacePoint);
const workspaceSettings = workspaceOverview.replace('/projects?', '/projects/settings?');
const workspacePage = (workbenchPage, workbenchRoute) => ({
  workbenchPage, workbenchRoute, workbenchProject: '/repo', workbenchProjectPoint: workspacePoint,
});

function clickCurrentWorkspace(f, shell) {
  const anchor = f.element('a');
  anchor.className = 'workbench-project-link';
  anchor.href = workspaceOverview;
  anchor.setAttribute('aria-current', 'page');
  Object.assign(anchor.dataset, {workbenchNode: '', workbenchProject: workspacePoint,
    workbenchProjectPoint: workspacePoint, phxLink: 'patch', phxLinkState: 'push'});
  anchor.closest = selector => selector === 'button, a' ? anchor : null;
  let prevented = false;
  shell.delegate('click', anchor, {button: 0, preventDefault() { prevented = true; }, stopPropagation() {}});
  // Model the server-rendered link's LiveView action only if Workbench left it alone.
  if (!prevented) anchor.click();
  return prevented;
}

test('the current sidebar row patches a fresh direct Project Settings visit back to its overview', () => {
  const f = fixture({initial: workspaceSettings});
  const shell = f.mount('project_settings', {detached: true, pageData: workspacePage('project_settings', workspaceSettings)});
  const settings = shell.live.tabs[0];
  assert.equal(settings.kind, 'settings');
  assert.equal(shell.live.currentTab, settings.key, 'the direct route captured and selected its pinned Settings tab');

  assert.equal(clickCurrentWorkspace(f, shell), false, 'the original overview link keeps ownership');
  assert.deepEqual(f.navigated, [workspaceOverview]);
  assert.deepEqual(f.navigationModes, ['patch']);

  f.at(workspaceOverview);
  shell.putPage(workspacePage('dashboard', workspaceOverview));
  f.emit('phx:navigate', {href: workspaceOverview});
  f.flush();
  assert.equal(shell.live.currentTab, null);
  assert.equal(shell.live.tabs[0].key, settings.key, 'leaving Settings does not close its tab');
  clickCurrentWorkspace(f, shell);
  assert.deepEqual(f.navigated, [workspaceOverview], 'an unchanged overview does not reopen Settings or patch itself');
  assert.deepEqual(shell.pushed, []);
  shell.live.destroyed();
});

test('the current sidebar row can restore a different remembered tab from Project Settings', () => {
  const compose = workspaceOverview + '&wb_task=1';
  const agents = '/agents?task=task-1&agent=agent-2#graph';
  const f = fixture({initial: workspaceSettings, tabs: [
    {...saved('project', '', compose), projectPath: workspacePoint, active: true},
    saved('task', 'task-1', agents),
  ]});
  const shell = f.mount('project_settings', {detached: true, pageData: workspacePage('project_settings', workspaceSettings)});
  const settings = shell.live.tabs.find(tab => tab.kind === 'settings');
  assert.equal(shell.live.currentTab, settings.key);
  assert.equal(settings.active, true);
  clickCurrentWorkspace(f, shell);
  assert.deepEqual(f.navigated, [agents], 'the last eligible scoped tab is used when Settings was active');
  assert.deepEqual(f.navigationModes, ['redirect']);
  assert.equal(shell.live.navigation.pending.key, taskKey('task-1'));
  assert.deepEqual(shell.pushed, []);
  shell.live.destroyed();
});

test('closing the last tab takes the explicit home route without starting a new draft', () => {
  const {hook, at, emit, flush, navigated} = fixture({initial: '/tasks?task=task-1', defaultDraft: DRAFT});
  Object.assign(hook.el.dataset, {workbenchPage: 'tasks', workbenchTask: 'task-1'});
  hook.onNavigation();
  hook.closeTab(taskKey('task-1'), false);
  hook.onNavigation();
  assert.equal(hook.tabs.length, 0, 'an outgoing patch cannot resurrect the closed view');
  const home = '/projects?wb_home=1&project=%2Frepo';
  assert.deepEqual(navigated, [home]);
  at(home);
  Object.assign(hook.el.dataset, {workbenchPage: 'dashboard', workbenchTask: ''});
  emit('phx:navigate', {href: home});
  flush();
  assert.deepEqual(navigated, [home]);
});

test('blank default goes through navigation once after restoration, without any event to start a session', () => {
  const empty = fixture({defaultDraft: DRAFT});
  empty.hook.onNavigation();
  empty.hook.onNavigation();
  empty.flush();
  assert.deepEqual(empty.navigated, [DRAFT]);
  empty.at(DRAFT);
  Object.assign(empty.hook.el.dataset, {workbenchPage: 'assistant', workbenchDraft: url(DRAFT).searchParams.get('wb_draft')});
  empty.emit('phx:navigate', {href: DRAFT});
  assert.equal(empty.hook.tabs[0].href, DRAFT);

  const restored = fixture({defaultDraft: DRAFT, tabs: [saved('task', 'task-1', '/tasks?task=task-1')]});
  restored.hook.onNavigation();
  restored.flush();
  assert.deepEqual(restored.navigated, []);

  const back = fixture({defaultDraft: DRAFT});
  back.hook.onNavigation();
  back.emit('popstate');
  back.flush();
  assert.deepEqual(back.navigated, []);
});

test('independent page metadata confirms settings only after matching the URL and replaces stale route fields', () => {
  const f = fixture();
  const root = {workbenchTask: 'old-task', workbenchSession: 'old-session', workbenchDraft: 'old-draft',
    workbenchTitle: 'Stale title', workbenchDefaultDraft: DRAFT};
  const dashboard = {workbenchPage: 'dashboard', workbenchNode: '', workbenchProject: '/repo', workbenchRoute: OVERVIEW};
  const shell = f.mount('dashboard', {dataset: root, pageData: dashboard});
  const {live, layout, putPage, mutate, section} = shell;
  assert.equal(live.routeConfirmed, true, 'old task, session and draft attributes do not reach the overview');
  f.flush();
  assert.deepEqual(f.navigated, [], 'the old default draft is not inherited');

  const point = 'vct:///workspaces/repo';
  const href = `/projects/settings?project=${encodeURIComponent(point)}&node=remote&panel=rules`;
  const settings = {workbenchPage: 'project_settings', workbenchNode: 'remote', workbenchProject: point,
    workbenchTitle: 'Project settings', workbenchRoute: href};
  const page = putPage({...settings, workbenchNode: 'old-node'}, {wrapped: true});
  assert.equal(live.routeConfirmed, false, 'destination metadata ahead of the URL is provisional');
  f.at(href);
  f.emit('phx:navigate', {href});
  assert.equal(live.routeConfirmed, false, 'the URL alone cannot confirm an old node');
  page.dataset.workbenchNode = 'remote';
  page.dataset.workbenchProject = '/old';
  section(page);
  assert.equal(live.routeConfirmed, false, 'the URL alone cannot confirm an old project');
  page.dataset.workbenchProject = point;
  page.dataset.workbenchRoute = href.replace('&panel=rules', '');
  section(page);
  assert.equal(live.routeConfirmed, false, 'a different query cannot confirm even on the right project');
  assert.equal(live.tabs.length, 0);

  page.dataset.workbenchRoute = href;
  mutate([{type: 'attributes', target: page, attributeName: 'data-workbench-route'}]);
  assert.equal(live.routeConfirmed, true, 'the independent attribute mutation rescans without root updated');
  assert.deepEqual(Array.from(live.tabs, tab => [tab.kind, tab.node, tab.projectPath, tab.href, tab.title]),
    [['settings', 'remote', point, href, 'Project settings']]);
  delete page.dataset.workbenchRoute;
  section(page);
  assert.equal(live.routeConfirmed, true, 'an omitted optional route guard is valid');
  page.dataset.workbenchRoute = '';
  mutate([{type: 'attributes', target: page, attributeName: 'data-workbench-route'}]);
  assert.equal(live.routeConfirmed, false, 'an explicitly empty route guard is not the same as omission');
  assert.equal(layout.dataset.workbenchPage, 'dashboard', 'do not rewrite the root’s server-owned metadata');
  assert.equal(layout.dataset.workbenchTask, root.workbenchTask);
  assert.equal(layout.dataset.workbenchTitle, root.workbenchTitle);
});

test('canonical local and remote settings links pin a distinct tab beside the project draft', () => {
  const point = 'vct:///workspaces/repo-tools';
  const encoded = encodeURIComponent(point);
  for (const node of ['', 'remote']) {
    const prefix = node ? `node=${node}&` : '';
    const route = `/projects/settings?${prefix}project=${encoded}`;
    const href = route + '#members';
    const id = url(DRAFT).searchParams.get('wb_draft');
    const draftHref = `/assistant?${prefix}wb_project=${encoded}&wb_draft=${id}`;
    const draft = {...saved('draft', id, draftHref), projectPath: point};
    const f = fixture({initial: href, tabs: [draft]});
    const {live, rail, pushed} = f.mount('project_settings', {dataset: {
      workbenchNode: node, workbenchProject: point, workbenchTask: '', workbenchDraft: id,
      workbenchDraftProject: point, workbenchDefaultDraft: draftHref, workbenchTitle: 'Project settings',
    }});

    const settingsKey = store.tabKey(node, point, 'settings', '');
    const draftKey = store.tabKey(node, point, 'draft', id);
    assert.equal(live.routeConfirmed, true);
    assert.equal(live.currentTab, settingsKey);
    assert.deepEqual(Array.from(live.tabs, tab => [tab.kind, tab.key, tab.href, tab.preview]), [
      ['draft', draftKey, draftHref, false], ['settings', settingsKey, href, false],
    ]);
    assert.deepEqual(rail.children.map(item => [item.dataset.tabKey, item.children[0].href,
      item.children[0].attrs['aria-current']]), [[settingsKey, href, 'page'], [draftKey, draftHref, undefined]]);
    f.flush();
    assert.deepEqual(f.navigated, [], 'loading settings does not open the default draft');
    assert.ok(!pushed.some(event => /draft/.test(event.name)), 'settings does not start or discard a draft');
  }
});

test('a confirmed page pairs the exact point rail with ordinary checkout tabs for overflow, cycling and close', () => {
  const point = 'vct:///workspaces/repo';
  const other = 'vct:///workspaces/other';
  const settingsHref = (scope, suffix = '') => `/projects/settings?project=${encodeURIComponent(scope)}${suffix}`;
  const draftHref = scope => `/assistant?wb_project=${encodeURIComponent(scope)}&wb_draft=draft`;
  const href = settingsHref(point, '#members');
  const task = '/tasks?task=task-1';
  const tabs = [saved('task', 'task-1', task), saved('draft', 'draft', draftHref(point)),
    saved('draft', 'draft', draftHref(other)), saved('settings', '', settingsHref(other)),
    saved('task', 'task-1', task + '&node=remote'), saved('settings', '', settingsHref(point, '&node=remote'))];
  const f = fixture({initial: href, tabs});
  const settings = {workbenchPage: 'project_settings', workbenchProject: point, workbenchTitle: 'Project settings'};
  const {live, rail, overflowList, putPage, mutate, pushed} = f.mount('project_settings', {pageData: settings});
  const settingsKey = store.tabKey('', point, 'settings', '');
  const draftKey = store.tabKey('', point, 'draft', 'draft');
  const railKeys = () => rail.children.map(tab => tab.dataset.tabKey);
  assert.deepEqual(railKeys(), [settingsKey, draftKey], 'stored checkout paths are not evidence of a mapping');

  const page = putPage({...settings, workbenchProject: '/repo', workbenchProjectPoint: point,
    workbenchRoute: settingsHref(other)});
  assert.deepEqual(railKeys(), [settingsKey, draftKey], 'a mismatched route cannot widen the rail');
  page.dataset.workbenchRoute = href.split('#')[0];
  mutate([{type: 'attributes', target: page, attributeName: 'data-workbench-route'}]);
  assert.deepEqual(railKeys(), [settingsKey, taskKey('task-1'), draftKey]);
  live.renderOverflowTabs();
  assert.deepEqual(overflowList.children.map(link => link.href), [href, task, draftHref(point)]);
  assert.equal(overflowList.children[0].attrs['aria-current'], 'page');
  assert.deepEqual(Array.from(live.tabs.slice(0, tabs.length), tab => [tab.href, tab.projectPath]),
    Array.from(store.restore(tabs), tab => [tab.href, tab.projectPath]), 'the combined rail never rekeys or relabels siblings');

  const anchor = overflowList.children[0];
  anchor.closest = selector => selector.startsWith('#workbench-tabs') ? overflowList : null;
  assert.equal(live.cycleTabWithKey({target: anchor, altKey: true, key: 'ArrowRight', preventDefault() {}, stopPropagation() {}}), true);
  assert.deepEqual(f.navigated, [task]);
  f.at(task);
  const taskPage = {workbenchPage: 'tasks', workbenchTask: 'task-1', workbenchProject: '/repo', workbenchRoute: task};
  putPage(taskPage);
  f.emit('phx:navigate', {href: task});
  assert.deepEqual(railKeys(), [taskKey('task-1')], 'an ordinary page without the pair keeps its existing path rail');
  putPage({...taskPage, workbenchProjectPoint: point});
  assert.deepEqual(railKeys(), [settingsKey, taskKey('task-1'), draftKey]);
  live.closeTab(taskKey('task-1'), false);
  assert.deepEqual(f.navigated, [task, draftHref(point)], 'close chooses the same next neighbour as the visible rail');
  assert.ok(!pushed.some(event => /draft/.test(event.name)), 'switching to an existing draft does not mutate any draft');
});

test('a scoped page observer handles insertion/removal, while clean patches leave the rail alone', () => {
  const f = fixture({initial: '/tasks?task=task-1'});
  const {live, layout, putPage, mutate, section, addRail, historyContent, observer: getObserver} = f.mount('tasks');
  const observer = getObserver();
  assert.equal(observer.target, layout, 'only this shell is observed');
  assert.ok(observer.options.attributeFilter.includes('data-workbench-project-point'));
  assert.ok(observer.options.attributeFilter.includes('data-workbench-route'));
  const page = putPage({workbenchPage: 'tasks', workbenchTask: 'task-1', workbenchProject: '/repo',
    workbenchTitle: 'New independent title'}, {wrapped: true});
  assert.equal(live.tabs[0].title, 'New independent title');
  f.trace.length = 0;
  const sameValues = putPage(page.dataset);
  section(sameValues);
  live.updated();
  mutate([{type: 'attributes', target: sameValues, attributeName: 'data-workbench-title'}]);
  assert.deepEqual(f.trace, [], 'a same-value marker patch/replacement does not sweep');

  const replacement = addRail();
  section(sameValues);
  assert.ok(replacement.dataset.signature, 'the patch probe still repairs a replaced rail');
  assert.equal(replacement.children[0].dataset.tabKey, taskKey('task-1'));
  f.trace.length = 0;
  section(historyContent);
  assert.deepEqual(f.trace, [], 'a section patch with unchanged probe inputs repairs the canvas without a sweep');
  f.trace.length = 0;
  section(layout, {workbenchForce: true});
  assert.ok(f.trace.some(([, part]) => part === 'preview'), 'the project preview timeout still forces a sweep');

  layout.dataset.workbenchTitle = 'Legacy root title';
  putPage(undefined);
  assert.equal(live.tabs[0].title, 'Legacy root title', 'removal restores the root fallback without root updated');
  live.destroyed();
  f.trace.length = 0;
  putPage(sameValues.dataset);
  section(historyContent);
  assert.deepEqual(f.trace, [], 'teardown releases both observer and section listener');
});

test('detached chrome sends scope to the shell and targets current routed/component DOM for commands', () => {
  const f = fixture({tabs: [saved('draft', 'remembered', DRAFT)]});
  const data = {workbenchPage: 'dashboard', workbenchProject: '/repo', workbenchShellScope: 'scope-1'};
  const shell = f.mount('dashboard', {detached: true, git: true, pageData: data});
  const {live, layout, chrome, pageHost, pushed, replies, putPage, mutate, nodes, panelButton, dialog} = shell;
  assert.equal(live.el, chrome);
  assert.equal(shell.observer().target, pageHost);
  assert.deepEqual(pushed, [{name: 'workbench_scope', payload: {token: 'scope-1'}}]);
  assert.deepEqual([...f.observed], [shell.rail], 'only the tab rail needs ResizeObserver');
  assert.equal(f.getWidths(layout)[0], '256px');
  assert.equal(chrome.style, undefined, 'shared widths are never written on the hook element');

  const project = f.element('div'), projectWindow = dialog();
  project.querySelector = selector => selector === '#workbench-project-window' ? projectWindow : null;
  project.append(projectWindow);
  const workspaceToggle = f.element('button');
  const paletteAction = panelButton('palette-create', {workbenchProjectWindow: 'create'});
  paletteAction.closest = selector => selector === '#project-omnibox' ? {} : null;
  const gitContent = f.element('section'), gitLabel = f.element('span');
  gitContent.dataset.workbenchGitScope = '/?project=%2Frepo';
  gitLabel.parentElement = shell.gitToggle;
  nodes.set('#workbench-git-content', gitContent);
  nodes.set('#workbench-git-toggle-label', gitLabel);
  const page = putPage(data, {parts: {
    '#workbench-project-window-component': project,
    '#workbench-project-window': projectWindow,
    '#workspace-toggle': workspaceToggle,
    '#workbench-git-portal': f.element('template'),
    ".project-palette-item[data-selected='true'][data-workbench-project-window]": paletteAction,
  }});
  live.disconnected();
  page.dataset.workbenchShellScope = 'scope-2';
  mutate([{type: 'attributes', target: page, attributeName: 'data-workbench-shell-scope'}]);
  assert.equal(pushed.length, 1);
  live.reconnected();
  shell.section(page);
  assert.deepEqual(pushed.at(-1), {name: 'workbench_scope', payload: {token: 'scope-2'}});
  assert.equal(pushed.length, 2, 'scope-only updates send one token, not a shell sweep or duplicate push');

  const paletteInput = Object.assign(f.element('input'), {closest: selector => selector === '.project-palette-overlay'});
  shell.delegate('keydown', paletteInput, {key: 'Enter', preventDefault() {}, stopPropagation() {}});
  assert.deepEqual(pushed.at(-1), {target: project, name: 'prepare', payload: {mode: 'create'}});
  replies.shift()();
  assert.equal(projectWindow.open, true);
  assert.deepEqual(pushed.at(-1), {target: page, name: 'close_project_palette', payload: {}});
  shell.dispatchPush('workbench_project_window_close');
  assert.equal(projectWindow.open, false);
  const select = panelButton('workspace-select', {workbenchProjectWindow: 'select'});
  shell.delegate('click', select, {button: 0, preventDefault() {}, stopPropagation() {}});
  replies.shift()();
  assert.deepEqual(pushed.at(-1), {target: page, name: 'workspace_close', payload: {}});
  assert.equal(f.document.activeElement, projectWindow);
  projectWindow.close();

  live.setGit(true);
  assert.deepEqual(pushed.at(-1), {target: gitContent, name: 'git_refresh', payload: {}});
  live.closeGitDiff();
  assert.deepEqual(pushed.at(-1), {target: gitContent, name: 'git_close_diff', payload: {}});
  const projects = f.element('section');
  nodes.set('#workbench-projects', projects);
  live.closeTab(live.tabs.find(tab => tab.kind === 'draft').key, false);
  assert.deepEqual(pushed.at(-1), {target: projects, name: 'discard_assistant_draft', payload: {id: 'remembered'}});

  live.openProjectWindow(select);
  putPage(undefined);
  replies.shift()();
  assert.equal(projectWindow.open, false, 'a stale prepare reply cannot resurrect a detached dialog');
  assert.equal(pushed.at(-1).name, 'prepare');
  live.closeGitDiff();
  live.openProjectWindow(select);
  assert.equal(pushed.at(-1).name, 'prepare', 'unmounted owners are never pushed to');
  live.destroyed();
  assert.equal(f.observed.size, 0);
});

test('both detached drawer close orders keep the canvas inert and return focus to an available control', () => {
  const f = fixture();
  f.viewport(900, false);
  const data = {workbenchPage: 'dashboard', workbenchProject: '/repo'};
  const shell = f.mount('dashboard', {detached: true, pageData: data});
  const {live, layout, chrome, panel, center, historyClose, toggle, putPage, mountSidebar} = shell;
  const {mobile, sidebar, main, hamburger, sidebarClose, sidebarOverlay} = mountSidebar();
  const scroll = f.element('div'), dialog = shell.dialog();
  const inertWrites = [];
  let locked = false;
  Object.defineProperty(scroll, 'inert', {
    get: () => locked,
    set(value) { locked = value; inertWrites.push(value); },
  });
  const page = putPage(data, {parts: {'#main-scroll': scroll, '#workbench-project-window': dialog}});
  const openLeft = () => hamburger.dispatchEvent(new Event('click'));
  const openRight = () => shell.delegate('click', toggle, {button: 0});
  const assertDrawers = (left, right) => {
    assert.equal(layout.hasAttribute('data-workbench-sidebar-drawer-open'), left);
    assert.equal(layout.hasAttribute('data-workbench-history-drawer-open'), right);
    assert.equal(scroll.inert, left || right);
    assert.equal(main.inert, left && !right, 'blocking chrome must not block the right drawer');
    assert.equal(center.inert, right);
    assert.equal(panel.inert, !right);
    assert.equal(sidebar.inert, right || !left);
  };
  assertDrawers(false, false);

  openLeft();
  assertDrawers(true, false);
  assert.equal(f.document.activeElement, sidebarClose);
  assert.equal(page.inert, false);
  assert.equal(dialog.inert, false);
  openRight();
  assertDrawers(true, true);
  assert.equal(chrome.hasAttribute('data-workbench-history-drawer-open'), false);
  assert.equal(f.document.activeElement, historyClose);
  assert.equal(shell.escape(historyClose), true);
  assertDrawers(true, false);
  assert.equal(f.document.activeElement, sidebarClose, 'right dismissal returns focus to the remaining left drawer');
  assert.equal(shell.escape(sidebarClose), true);
  assertDrawers(false, false);
  assert.equal(f.document.activeElement, hamburger);

  openLeft();
  openRight();
  sidebarOverlay.dispatchEvent(new Event('click'));
  assertDrawers(false, true);
  assert.equal(f.document.activeElement, historyClose, 'left dismissal must not steal focus from the right drawer');
  shell.delegate('click', shell.overlay, {button: 0});
  assertDrawers(false, false);
  assert.equal(f.document.activeElement, toggle);
  assert.deepEqual(inertWrites, [true, false, true, false], 'the canvas never unlocks while either drawer is open');

  openLeft();
  mobile.destroyed();
  assertDrawers(false, false);
  assert.equal(f.document.body.classList.contains('overflow-hidden'), false);
  live.destroyed();
});

test('the real drawer and committed page bridge repair replaced or morphed scrollers', () => {
  const f = fixture();
  f.viewport(900, false);
  const shell = f.mount('dashboard', {detached: true});
  const {live, putPage, mutate, mountSidebar} = shell;
  const {mobile, hamburger} = mountSidebar();
  const data = {workbenchPage: 'dashboard', workbenchProject: '/repo', workbenchShellScope: 'committed'};
  const scroll = f.element('div');
  const parts = {'#main-scroll': scroll};
  const page = putPage(data, {parts});
  hamburger.dispatchEvent(new Event('click'));
  assert.equal(scroll.inert, true);
  scroll.inert = false;
  live.updated();
  assert.equal(scroll.inert, true, 'clean shell patches repair inert');
  scroll.inert = false;
  mutate([{type: 'attributes', target: scroll, attributeName: 'inert'}]);
  assert.equal(scroll.inert, true, 'a routed patch is independent of shell updated()');

  const replacement = f.element('div');
  page.replaceChildren(replacement);
  parts['#main-scroll'] = replacement;
  mutate([{type: 'childList', target: page}]);
  assert.equal(replacement.inert, true, 'same marker and token, new scroller');
  assert.equal(scroll.inert, false, 'the former scroller is released');
  const next = f.element('div');
  putPage({...data, workbenchShellScope: 'next'}, {parts: {'#main-scroll': next}});
  assert.equal(replacement.inert, false);
  assert.equal(next.inert, true, 'a routed root replacement inherits the drawer state');
  assert.deepEqual(shell.pushed.map(({payload}) => payload.token), ['committed', 'next']);

  f.changeBreakpoint(1100, false);
  assert.equal(next.inert, false, 'leaving the mobile breakpoint dismisses the left drawer');
  f.changeBreakpoint(900, false);
  hamburger.dispatchEvent(new Event('click'));
  assert.equal(next.inert, true);
  live.destroyed();
  assert.equal(next.inert, false, 'teardown releases the current scroller');
  const later = f.element('div');
  putPage(data, {parts: {'#main-scroll': later}});
  assert.equal(later.inert, false);
  assert.deepEqual(shell.pushed.map(({payload}) => payload.token), ['committed', 'next']);
  mobile.destroyed();
});

test('an attached marker inside the scroller retains legacy drawer access and focus return', () => {
  const f = fixture();
  f.viewport(900, false);
  const shell = f.mount('dashboard', {pageData: {workbenchPage: 'dashboard', workbenchProject: '/repo'}});
  const {live, nodes, center, mountSidebar} = shell;
  const {mobile, main, hamburger, sidebarClose} = mountSidebar();
  const scroll = f.element('div');
  scroll.append(nodes.get(PAGE_MARKER));
  nodes.set('#main-scroll', scroll);
  center.append(scroll);
  hamburger.dispatchEvent(new Event('click'));
  assert.equal(main.inert, true);
  assert.equal(scroll.inert, true);
  assert.equal(shell.escape(sidebarClose), true);
  assert.equal(main.inert, false);
  assert.equal(scroll.inert, false);
  assert.equal(f.document.activeElement, hamburger);
  mobile.destroyed();
  live.destroyed();
});

test('a preview timeout and a Git diff close reconcile only the canvas and preserve focus return', () => {
  const f = fixture();
  const data = {workbenchPage: 'dashboard', workbenchProject: '/repo', workbenchAccentDefault: 'teal'};
  const shell = f.mount('dashboard', {detached: true, git: true, pageData: data});
  const {live, layout, center, git, putPage, nodes, panelButton} = shell;
  const scroll = f.element('div'), title = f.element('h1'), prompt = f.element('textarea'), window = shell.dialog();
  scroll.append(prompt);
  const gitContent = f.element('section');
  nodes.set('#workbench-git-content', gitContent);
  nodes.set('#workbench-git-diff-title', title);
  const page = putPage(data, {parts: {'#main-scroll': scroll, '#prompt': prompt,
    '#workbench-git-portal': f.element('template'), '#workbench-project-window': window}});
  assert.equal(layout.dataset.accentColor, 'teal');
  f.changeBreakpoint(1100, false);
  live.switchProject({key: 'preview', projectPath: '/other', node: ''});
  assert.equal(scroll.inert, true);
  assert.equal(center.inert, true);
  assert.equal(page.inert, false);
  assert.equal(window.inert, false);
  f.expire();
  assert.equal(scroll.inert, false, 'the preview timeout emits a section event and clears the blocker');

  shell.delegate('click', shell.gitToggle, {button: 0});
  assert.equal(git.inert, false);
  assert.equal(scroll.inert, true, 'narrow Git uses the same drawer blocker as History');
  assert.equal(f.document.activeElement, shell.gitClose);
  shell.delegate('click', panelButton('preview', {workbenchGitPreview: ''}), {button: 0});
  gitContent.dataset.workbenchGitDiff = 'lib/file';
  shell.section(gitContent);
  assert.equal(f.document.activeElement, title, 'closing the narrow Git drawer lets the diff title receive focus');
  assert.equal(scroll.inert, true);
  shell.delegate('click', panelButton('new-task', {workbenchNewTask: ''}), {
    button: 0, preventDefault() {}, stopPropagation() {},
  });
  assert.equal(shell.pushed.at(-1).name, 'git_close_diff');
  delete gitContent.dataset.workbenchGitDiff;
  shell.section(gitContent);
  f.flush();
  assert.equal(scroll.inert, false);
  assert.equal(f.document.activeElement, prompt, 'the formerly inert prompt can receive focus');
  live.destroyed();
});

test('the shell Settings dialog survives page replacement and retries only scoped dashboard selection', () => {
  const f = fixture();
  const shell = f.mount('dashboard', {detached: true, settings: true,
    pageData: {workbenchPage: 'dashboard', workbenchProject: '/repo'}});
  const {live, settingsButton, settingsFrame, settingsWindow, putPage, pushed} = shell;
  const message = {origin: 'https://example.test', source: settingsFrame.contentWindow, data: 'genesis:close-settings-window'};
  const click = (button, options = {}) => shell.delegate('click', button, {button: 0, preventDefault() {}, ...options});
  click(settingsButton, {ctrlKey: true});
  assert.equal(settingsWindow.open, false);
  click(settingsButton);
  assert.equal(settingsWindow.open, true);
  assert.equal(settingsFrame.src, '/settings/window');
  const current = putPage({workbenchPage: 'dashboard', workbenchProject: '/repo'}, {parts: {
    '#dashboard-root[data-task-draft-scope]': f.element('div'),
  }});
  assert.equal(settingsWindow.open, true);
  f.message({...message, source: {}});
  assert.equal(settingsWindow.open, true, 'a different window cannot dismiss Settings');
  f.message(message);
  assert.equal(settingsWindow.open, false);
  assert.equal(settingsFrame.src, undefined);
  assert.deepEqual(pushed, [{target: current, name: 'retry_model_selection', payload: {}}]);

  click(shell.panelButton('task-model-setup', {workbenchSettings: '/settings/window?node=remote&category=llm'}));
  assert.equal(settingsFrame.src, '/settings/window?node=remote&category=llm');
  putPage({workbenchPage: 'project_settings', workbenchProject: '/repo'});
  settingsWindow.close();
  assert.equal(pushed.length, 1, 'an unscoped route cannot receive a model retry');
  live.destroyed();
});

test('synthetic settings navigation patches a Projects shell and redirects across roots', () => {
  const href = '/projects/settings?project=vct%3A%2F%2F%2Fworkspaces%2Frepo';
  const f = fixture();
  const {live} = f.mount('dashboard', {pageData: {workbenchPage: 'dashboard', workbenchProject: '/repo'}});
  live.navigate(href);
  f.at(href);
  f.emit('phx:navigate', {href});
  live.navigate('/tasks?task=task-1');
  assert.deepEqual(f.navigated, [href, '/tasks?task=task-1']);
  assert.deepEqual(f.navigationModes, ['patch', 'redirect']);
});

const widthPreference = {left: 410, right: 520};
const widthPixels = ['410px', '520px'];
const resizerAria = (min, max, now) => ({'aria-valuemin': min, 'aria-valuemax': max, 'aria-valuenow': now});
test('mount registers the project window close push handler exactly once', () => {
  const {events} = fixture().mount('dashboard');
  assert.deepEqual(events.map(ref => ref.name), ['workbench_project_window_close']);
});

test('mount and replace-root navigation restore widths before preview, dock, tab scroll and overflow', () => {
  const tasks = '/tasks?task=task-1';
  const review = '/review/task-1/commit/abcd';
  const f = fixture({initial: tasks, widths: widthPreference, historyOpen: true});
  for (const [path, page, back] of [[tasks, 'tasks'], [review, 'review'], [tasks, 'tasks', true]]) {
    f.trace.length = 0;
    f.at(path);
    if (back) f.emit('popstate');
    const {live, rail, panel, control, left, right} = f.mount(page);
    assert.deepEqual(left.attrs, resizerAria('192', '480', '410'));
    assert.deepEqual(right.attrs, resizerAria('264', '640', '520'));
    assert.equal(live.tabs[0].href, path);
    assert.equal(panel.hidden, false, 'the persisted dock still opens without an entrance');
    assert.equal(control.hidden, false, 'the rail is measured with both saved widths and the dock open');
    assert.deepEqual(f.trace.filter(([kind]) => kind === 'geometry'),
      ['preview', 'panel seed', 'current tab scroll', 'overflow'].map(part => ['geometry', part, ...widthPixels]));
    assert.ok(f.observed.has(rail));
    live.destroyed();
    assert.equal(f.observed.size, 0);
  }
});

test('a same-route morph repairs missing and reset widths and ARIA without sweeping an unchanged shell', () => {
  const f = fixture({initial: '/tasks?task=task-1', widths: widthPreference, historyOpen: true});
  const {live, layout, inline, left, addHandle} = f.mount('tasks');
  f.trace.length = 0;
  inline.delete('--workbench-left-width');
  inline.set('--workbench-right-width', '336px');
  delete left.attrs['aria-valuemin'];
  left.attrs['aria-valuenow'] = '256';
  const right = addHandle('right');
  const syncState = live.syncState;
  live.syncState = function (...args) {
    assert.deepEqual(f.getWidths(layout), widthPixels, 'repair before the sweep decision');
    assert.deepEqual(left.attrs, resizerAria('192', '480', '410'));
    assert.deepEqual(right.attrs, resizerAria('264', '640', '520'));
    return syncState.apply(this, args);
  };
  live.updated();
  assert.deepEqual(f.trace, [
    ['style', '--workbench-left-width', '410px'], ['attr', 'left', 'aria-valuemin', '192'],
    ['attr', 'left', 'aria-valuenow', '410'], ['style', '--workbench-right-width', '520px'],
    ...Object.entries(right.attrs).map(([name, value]) => ['attr', 'right', name, value]),
    ['geometry', 'overflow', ...widthPixels],
  ]);
  f.trace.length = 0;
  live.updated();
  assert.deepEqual(f.trace, [], 'a stable patch neither writes widths/ARIA nor measures layout');
  delete right.attrs['aria-valuenow'];
  live.updated();
  assert.deepEqual(f.trace, [['attr', 'right', 'aria-valuenow', '520']], 'ARIA-only repair needs no layout');

  f.trace.length = 0;
  inline.delete('--workbench-right-width');
  layout.dataset.workbenchTitle = 'Updated task';
  live.updated();
  assert.ok(f.trace.some(([, part]) => part === 'panel sync'), 'a dirty patch still sweeps');
  assert.ok(f.trace.filter(([kind]) => kind === 'geometry').every((entry) =>
    entry[2] === widthPixels[0] && entry[3] === widthPixels[1]), 'sweep geometry sees the repaired widths');
});

test('the overflow check follows a replaced rail or control and subsequent geometry changes', () => {
  const f = fixture({initial: '/tasks?task=task-1', widths: widthPreference, historyOpen: true});
  const {live, rail, control, addRail, addOverflow} = f.mount('tasks');
  const replacement = addRail();
  replacement.dataset.signature = rail.dataset.signature;
  replacement.children = [...rail.children];
  replacement.extent = 600;
  f.trace.length = 0;
  live.updated();
  assert.deepEqual(f.trace, [['geometry', 'overflow', ...widthPixels]]);
  assert.equal(control.hidden, true);
  assert.deepEqual([...f.observed], [replacement]);
  replacement.extent = 800;
  f.measure(); // A size observation (e.g. a dock or collapse transition) needs no LiveView patch.
  assert.equal(control.hidden, false);
  const newControl = addOverflow();
  live.updated();
  assert.equal(newControl.hidden, false);
});

test('drag and viewport changes keep width geometry current without persisting a clamp', () => {
  const f = fixture({initial: '/tasks?task=task-1', widths: widthPreference, historyOpen: true});
  const {live, layout, left, right, panel, center, inline} = f.mount('tasks');
  live.onPointerDown({target: left, button: 0, pointerId: 1, clientX: 410, preventDefault() {}});
  live.onPointerMove({pointerId: 1, clientX: 455});
  assert.deepEqual(f.getWidths(layout), ['455px', '520px']);
  assert.deepEqual(f.storedWidths(), widthPreference);
  delete layout.dataset.workbenchResizing;
  inline.clear();
  live.updated();
  assert.equal(layout.dataset.workbenchResizing, 'left');
  assert.deepEqual(f.getWidths(layout), ['455px', '520px'], 'a mid-drag morph must not restore the old preference');
  live.onPointerEnd({pointerId: 1});
  assert.equal(layout.dataset.workbenchResizing, undefined);
  assert.deepEqual(f.storedWidths(), {left: 455, right: 520});
  f.viewport(1280);
  f.trace.length = 0;
  f.emit('resize');
  assert.deepEqual(f.trace.filter(([kind]) => kind === 'geometry'),
    [['geometry', 'overflow', '455px', '345px']]);
  assert.deepEqual(right.attrs, resizerAria('264', '345', '345'));
  assert.deepEqual(f.storedWidths(), {left: 455, right: 520});
  f.viewport(1200, false);
  live.onResize();
  assert.equal(panel.hidden, true, 'crossing into overlay mode still dismisses the dock');
  assert.deepEqual(f.getWidths(layout), ['455px', '520px']);
  live.setHistory(true);
  assert.equal(center.inert, true);
  assert.equal(right.hidden, true, 'resize handle remains hidden in drawer mode');
});

function assertNoDrawer(shell) {
  assert.equal(shell.git.hidden, true);
  assert.equal(shell.git.inert, true);
  assert.equal(shell.panel.hidden, true);
  assert.equal(shell.overlay.hidden, true);
  assert.equal(shell.right.hidden, true);
  assert.equal(shell.center.inert, false);
  assert.equal(shell.layout.hasAttribute('data-workbench-history-drawer-open'), false);
  for (const trigger of [shell.gitToggle, shell.toggle]) assert.equal(trigger.getAttribute('aria-expanded'), 'false');
}

function dismissWithEscape(live, target) {
  let handled = false;
  live.onKey({key: 'Escape', target, preventDefault() { handled = true; }});
  assert.equal(handled, true);
}

test('crossing from 1840px to 1279px dismisses Git and restores only lost dock focus', () => {
  for (const focus of ['gitClose', 'right', 'center']) {
    const f = fixture({historyOpen: true});
    f.viewport(1840);
    const shell = f.mount('dashboard', {git: true});
    shell.live.click({target: shell.gitToggle});
    assert.equal(shell.git.hidden, false);
    assert.equal(shell.panel.hidden, true, 'Git is in front of the remembered History dock');
    assert.equal(shell.right.hidden, false);
    shell[focus].focus();
    f.changeBreakpoint(1279, false);
    assertNoDrawer(shell);
    assert.equal(f.document.activeElement, focus === 'center' ? shell.center : shell.gitToggle, focus);
    assert.deepEqual(f.storedDocks(), ['true', 'true'], 'automatic dismissal does not change desktop choices');
  }
});

test('same-project Review remount at 1279px ignores both desktop flags but allows explicit drawers', () => {
  const review = '/review/task-1';
  const f = fixture({initial: '/tasks?task=task-1', historyOpen: true});
  f.viewport(1840);
  const from = f.mount('tasks', {git: true});
  from.live.click({target: from.gitToggle});
  f.changeBreakpoint(1279, false);
  f.emit('phx:page-loading-start', {kind: 'redirect', to: review});
  from.live.destroyed();
  f.at(review);
  const to = f.mount('review', {git: true});
  f.emit('phx:navigate', {href: review});
  assert.equal(to.live.tabs[0].href, review);
  assertNoDrawer(to);

  for (const [toggle, close, panel] of [[to.gitToggle, to.gitClose, to.git], [to.toggle, to.historyClose, to.panel]]) {
    to.live.click({target: toggle});
    assert.equal(panel.hidden, false);
    assert.equal(toggle.getAttribute('aria-expanded'), 'true');
    assert.equal(to.center.inert, true);
    assert.equal(f.document.activeElement, close);
    dismissWithEscape(to.live, close);
    assertNoDrawer(to);
    assert.equal(f.document.activeElement, toggle);
    assert.deepEqual(f.storedDocks(), ['true', 'true'], 'narrow gestures do not change desktop choices');
  }

  to.live.click({target: to.gitToggle});
  Object.assign(to.layout.dataset, pendingHistory);
  to.live.updated();
  assertNoDrawer(to);
  assert.equal(f.document.activeElement, to.fallback, 'unverified scope uses the shell fallback');
  settleHistory(to);
  assertNoDrawer(to);

  to.live.destroyed();
  f.viewport(1840, true);
  const desktop = f.mount('review', {git: true});
  assert.equal(desktop.git.hidden, false, 'a desktop mount still restores the explicit dock choice');
  desktop.live.click({target: desktop.gitClose});
  assert.equal(desktop.panel.hidden, false, 'closing desktop Git reveals the remembered History dock');
  assert.deepEqual(f.storedDocks(), ['true', 'false']);
});

const pendingHistory = {workbenchProject: '', workbenchHistoryScopePending: 'true'};

function settleHistory(shell, project = '/repo') {
  delete shell.layout.dataset.workbenchHistoryScopePending;
  shell.layout.dataset.workbenchProject = project;
  shell.live.updated();
}

function scrollHistory(shell, top) {
  shell.rows.scrollTop = top;
  shell.event('scroll', shell.rows);
}

test('an open desktop dock reserves its saved width through a pending remount without exposing content', () => {
  const f = fixture({historyOpen: true, widths: {left: 300, right: 425}});
  const from = f.mount('dashboard', {rows: {}});
  scrollHistory(from, 200);
  from.live.destroyed();
  assert.equal(from.captured.has('scroll'), false);
  assert.equal(from.captured.has('input'), false);

  const to = f.mount('review', {dataset: pendingHistory, rows: {top: 33}});
  assert.deepEqual(f.getWidths(to.layout), ['300px', '425px']);
  assert.equal(to.panel.hidden, false);
  assert.equal(to.panel.inert, true);
  assert.equal(to.historyContent.style.visibility, 'hidden');
  assert.equal(to.toggle.getAttribute('aria-expanded'), 'false');
  assert.equal(to.toggle.inert, true);
  assert.equal(to.right.hidden, false);
  assert.equal(to.right.inert, true);
  assert.equal(to.center.inert, false, 'reserving a dock is not opening a drawer');
  to.historyContent.style.visibility = '';
  to.panel.hidden = true;
  to.live.updated();
  assert.equal(to.historyContent.style.visibility, 'hidden', 'a same-marker morph repairs the stale frame');
  assert.equal(to.panel.hidden, false);
  const newRows = to.putRows({loading: true});
  settleHistory(to);
  assert.equal(to.panel.hidden, false, 'resolving scope does not close and reopen the panel');
  assert.equal(to.panel.inert, false);
  assert.equal(to.historyContent.style.visibility, '');
  assert.equal(to.right.inert, false);
  assert.equal(to.toggle.getAttribute('aria-expanded'), 'true');
  assert.equal(newRows.rows.scrollTop, 0);
  newRows.rows.dataset.loading = 'false';
  to.live.updated();
  assert.equal(newRows.rows.scrollTop, 200, 'loading settlement works even on a no-sweep patch');
});

test('same-shell pending scope releases focus and ends at unavailable/unscoped History', () => {
  const f = fixture({historyOpen: true});
  const shell = f.mount('tasks', {rows: {}});
  scrollHistory(shell, 150);
  f.document.activeElement = shell.rows;
  Object.assign(shell.layout.dataset, pendingHistory);
  shell.live.updated();
  assert.equal(shell.panel.hidden, false);
  assert.equal(f.document.activeElement, shell.fallback);
  assert.equal(shell.historyContent.style.visibility, 'hidden');
  shell.clearRows();
  settleHistory(shell, '');
  assert.equal(shell.panel.hidden, true);
  shell.live.destroyed();
  const back = f.mount('tasks', {rows: {}});
  assert.equal(back.rows.scrollTop, 0, 'unscoped settlement discards the old offset');
});

test('pending History reserves no space without an outgoing dock, on another node, or in overlay mode', () => {
  const fresh = fixture({historyOpen: true}).mount('agents', {dataset: pendingHistory});
  assert.equal(fresh.panel.hidden, true, 'a preference alone is not an open dock');
  for (const boundary of ['node', 'narrow']) {
    const f = fixture({historyOpen: true});
    const from = f.mount('tasks', {rows: {}});
    scrollHistory(from, 220);
    from.live.destroyed();
    if (boundary === 'narrow') f.viewport(1000, false);
    const to = f.mount('agents', {dataset: {...pendingHistory,
      workbenchNode: boundary === 'node' ? 'remote' : ''}, rows: {}});
    assert.equal(to.panel.hidden, true, boundary);
    assert.equal(to.center.inert, false, boundary);
    assert.equal(to.layout.hasAttribute('data-workbench-history-drawer-open'), false, boundary);
    settleHistory(to);
    assert.equal(to.panel.hidden, boundary === 'narrow');
    assert.equal(to.rows.scrollTop, 0);
  }
});

test('History can transfer before late outgoing hook teardown without reviving its old position', () => {
  const f = fixture({historyOpen: true});
  const from = f.mount('dashboard', {rows: {}});
  from.rows.scrollTop = 180; // no scroll event delivered yet
  const to = f.mount('review', {rows: {}});
  assert.equal(to.rows.scrollTop, 180);
  scrollHistory(to, 330);
  to.live.destroyed();
  from.live.destroyed();
  const next = f.mount('agents', {rows: {}});
  assert.equal(next.rows.scrollTop, 330);
});

test('Back/Forward remounts share the offset only when node, project and view filters still match', () => {
  const f = fixture({historyOpen: true});
  let shell = f.mount('dashboard', {rows: {}});
  scrollHistory(shell, 180);
  for (const path of ['/review/task-1', OVERVIEW, '/review/task-1']) {
    shell.live.destroyed();
    f.at(path);
    f.emit('popstate');
    shell = f.mount(path === OVERVIEW ? 'dashboard' : 'review', {rows: {}});
    assert.equal(shell.rows.scrollTop, 180, path);
  }
  for (const options of [{dataset: {workbenchProject: '/other'}}, {rows: {filter: ''}},
    {rows: {status: 'running'}}, {rows: {query: 'query'}}, {rows: {kind: 'conversations'}}]) {
    const f = fixture({historyOpen: true});
    const from = f.mount('dashboard', {rows: {}});
    scrollHistory(from, 180);
    from.live.destroyed();
    const to = f.mount('review', {rows: {}, ...options});
    assert.equal(to.rows.scrollTop, 0, JSON.stringify(options));
  }
});

test('History scroll restoration waits for explicit pagination, clamps at the end, and yields to user input', () => {
  for (const action of ['page', 'clamp', 'wheel', 'keydown', 'scroll', 'filter']) {
    const f = fixture({historyOpen: true});
    const from = f.mount('dashboard', {rows: {}});
    scrollHistory(from, 800);
    from.live.destroyed();
    const to = f.mount('review', {rows: {more: true, max: 120}});
    assert.equal(to.rows.scrollTop, 0, 'the first page cannot restore the old offset');
    if (action === 'page') {
      to.event('pointerdown', to.moreButton);
      to.event('keydown', to.moreButton, {key: 'Enter'});
    }
    if (action === 'keydown') to.event('keydown', to.rows, {key: 'PageDown'});
    if (action === 'wheel') to.event('wheel', to.rows);
    if (action === 'scroll') scrollHistory(to, 70);
    if (action === 'filter') {
      const input = to.form.elements.query;
      input.closest = () => to.form;
      input.value = 'different';
      to.event('input', input);
      input.value = ''; // even if the server later renders the old filter again
    }
    to.moreButton.present = false;
    to.rows.scrollHeight = to.rows.clientHeight + (action === 'clamp' ? 300 : 1000);
    to.live.updated();
    assert.equal(to.rows.scrollTop, {page: 800, clamp: 300, wheel: 0, keydown: 0, scroll: 70, filter: 0}[action], action);
  }
});
