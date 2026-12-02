const {test} = require('node:test');
const assert = require('node:assert/strict');
const {load} = require('./workbench_test_support.cjs');

function fixture({detached = true, resize = true} = {}) {
  const mutations = new Set(), sizes = new Set(), frames = new Map();
  const writes = [], reads = [], changes = [], tokens = [];
  const window = new EventTarget();
  const location = new URL('https://example.test/tasks');
  let nextFrame = 0;

  class MutationObserver {
    constructor(callback) { this.callback = callback; this.records = []; }
    observe(target, options) { Object.assign(this, {target, options}); mutations.add(this); }
    disconnect() { mutations.delete(this); this.records.length = 0; }
  }
  class ResizeObserver {
    constructor(callback) { this.callback = callback; this.targets = new Set(); }
    observe(target) { this.targets.add(target); sizes.add(this); }
    unobserve(target) { this.targets.delete(target); }
    disconnect() { sizes.delete(this); this.targets.clear(); }
  }

  function mutation(record) {
    for (const observer of mutations) {
      const {target, options} = observer;
      if (target !== record.target && !(options.subtree && target.contains(record.target))) continue;
      if (record.type === 'attributes' && !options.attributeFilter.includes(record.attributeName)) continue;
      if (record.type === 'childList' && !options.childList) continue;
      observer.records.push(record);
    }
  }

  function node(id, dataset = {}) {
    const style = new Map();
    const element = {
      id, dataset: {...dataset}, parent: null, children: [],
      rect: {left: 0, top: 0, width: 0, height: 0},
      getBoundingClientRect() { reads.push(this.id); return this.rect; },
      matches(selector) {
        const [, expectedId, marker] = /^(?:#([\w-]+))?(\[data-workbench-page\])?$/.exec(selector);
        return (!expectedId || expectedId === this.id) && (!marker || Object.hasOwn(this.dataset, 'workbenchPage'));
      },
      querySelector(selector) {
        for (const child of this.children) {
          const match = child.matches(selector) ? child : child.querySelector(selector);
          if (match) return match;
        }
        return null;
      },
      contains(el) { return el === this || this.children.some(child => child.contains(el)); },
      append(...children) {
        for (const child of children) {
          child.parent?.remove(child);
          child.parent = this;
          this.children.push(child);
        }
        mutation({type: 'childList', target: this});
      },
      remove(child) {
        assert.equal(child.parent, this);
        this.children.splice(this.children.indexOf(child), 1);
        child.parent = null;
        mutation({type: 'childList', target: this});
      },
      patch(patch) {
        for (const [key, value] of Object.entries(patch)) {
          if (value === undefined) delete this.dataset[key];
          else this.dataset[key] = value;
          const attributeName = `data-${key.replace(/[A-Z]/g, letter => `-${letter.toLowerCase()}`)}`;
          mutation({type: 'attributes', target: this, attributeName});
        }
      },
      style: {
        getPropertyValue(name) { return style.get(name) ?? ''; },
        setProperty(name, value) { writes.push([id, name, value]); style.set(name, value); },
        removeProperty(name) { writes.push([id, name]); style.delete(name); },
      },
    };
    return element;
  }

  const api = load('workbench_page', '{readWorkbenchPage, createWorkbenchPageBridge}', {
    MutationObserver, ResizeObserver: resize ? ResizeObserver : undefined, window, location,
    requestAnimationFrame(fn) { frames.set(nextFrame, fn); return nextFrame++; },
    cancelAnimationFrame(id) { frames.delete(id); },
  });
  const layout = node('app-layout', {
    workbenchPage: 'legacy', workbenchTitle: 'Shell title', workbenchProject: '/shell',
    workbenchShellScope: 'not-a-page-token', workbenchHistoryScopePending: 'true',
    workbenchAccentDefault: 'blue', workbenchClose: 'Close tab',
  });
  layout.rect = {left: 12.25, top: 35, width: 1300, height: 800};
  // The positioning marker is assigned through dataset, not setAttribute.
  layout.dataset = new Proxy(layout.dataset, {
    set(data, key, value) { writes.push([layout.id, key, value]); data[key] = value; return true; },
    deleteProperty(data, key) {
      if (Object.hasOwn(data, key)) writes.push([layout.id, key]);
      return delete data[key];
    },
  });
  const shell = node('workbench-shell');
  const chrome = node('workbench-chrome');
  const slot = node('workbench-page-slot');
  slot.rect = {left: 312.75, top: 144.5, width: 641.25, height: 660};
  chrome.append(slot);
  shell.append(chrome);
  const host = node('workbench-page-host');
  const root = node('phx-routed', {phxMain: ''});
  host.append(root);
  if (detached) layout.append(host);
  layout.append(shell);

  return {
    ...api, layout, host, root, shell, chrome, slot, node, changes, tokens, window, location, frames, writes, reads,
    marker(data = {}) { return node('workbench-page', {workbenchPage: 'tasks', ...data}); },
    bridge() {
      return api.createWorkbenchPageBridge({layout, chrome,
        onChange: page => changes.push(page), sendScope: token => tokens.push(token)});
    },
    flushMutations() {
      for (const observer of mutations) {
        const records = observer.records.splice(0);
        if (records.length) observer.callback(records);
      }
    },
    resize(...targets) {
      for (const observer of sizes) {
        const entries = targets.filter(target => observer.targets.has(target)).map(target => ({target}));
        if (entries.length) observer.callback(entries);
      }
    },
    flushFrames() {
      for (const [id, fn] of [...frames]) {
        frames.delete(id);
        fn();
      }
    },
    observedSizes() { return [...sizes].flatMap(observer => [...observer.targets]); },
  };
}

const PROPS = ['x', 'y', 'width', 'height'].map(key => `--workbench-page-${key}`);
const geometry = layout => PROPS.map(property => layout.style.getPropertyValue(property));

test('the detached host alone owns page metadata and missing fields do not inherit from chrome', () => {
  const f = fixture();
  // An exact-looking chrome marker and a noncanonical hosted marker are not the routed page.
  f.chrome.append(f.marker({workbenchShellScope: 'decoy'}));
  f.root.append(f.node('unrelated', {workbenchPage: 'reviews'}));
  const absent = f.readWorkbenchPage(f.layout);
  assert.equal(absent.element, null);
  for (const key of ['Page', 'Project', 'Title', 'HistoryScopePending', 'AccentDefault', 'ShellScope']) {
    assert.equal(absent.data[`workbench${key}`], undefined, `no fallback for ${key}`);
  }
  assert.equal(absent.data.workbenchClose, 'Close tab');

  const marker = f.marker({workbenchPage: '', workbenchAccentDefault: 'amber', workbenchHistoryScopePending: 'true'});
  f.root.append(marker);
  const present = f.readWorkbenchPage(f.layout);
  assert.equal(present.element, marker);
  assert.equal(present.data.workbenchPage, '', 'an explicit empty page key is not an absent page');
  assert.notEqual(present.signature, absent.signature);
  assert.equal(present.data.workbenchAccentDefault, 'amber');
  assert.equal(present.data.workbenchHistoryScopePending, 'true');
  assert.equal(present.data.workbenchProject, undefined);
  assert.equal(present.data.workbenchClose, 'Close tab');

  for (const [key, value] of [['workbenchRoute', ''], ['workbenchAccentDefault', 'emerald'], ['workbenchHistoryScopePending', undefined]]) {
    marker.patch({[key]: value});
    assert.notEqual(f.readWorkbenchPage(f.layout).signature, present.signature, `${key} is a metadata input`);
    marker.patch({[key]: present.data[key]});
  }
});

test('initial read is synchronous; only committed marker insertions, patches and removals notify', () => {
  const f = fixture();
  const first = f.marker({workbenchTitle: 'Task', workbenchShellScope: 'first'});
  f.root.append(first);
  const bridge = f.bridge();
  assert.deepEqual(f.changes, []);
  bridge.syncPage();
  assert.equal(f.changes[0].element, first);
  assert.deepEqual(f.tokens, ['first']);

  f.location.pathname = '/projects';
  f.window.dispatchEvent(new Event('popstate'));
  f.window.dispatchEvent(new Event('phx:page-loading-start'));
  f.window.dispatchEvent(new Event('phx:page-loading-stop'));
  f.chrome.append(f.marker({workbenchShellScope: 'foreign'}));
  const arbitrary = f.node('unrelated');
  f.root.append(arbitrary);
  arbitrary.patch({workbenchShellScope: 'not-on-marker'});
  f.flushMutations();
  assert.equal(f.changes.length, 1);
  assert.deepEqual(f.tokens, ['first']);

  first.patch({workbenchShellScope: 'second'});
  f.flushMutations();
  assert.deepEqual(f.tokens, ['first', 'second']);
  assert.equal(f.changes.at(-1).data.workbenchShellScope, 'second');
  assert.equal(f.changes.at(-1).signature, f.changes[0].signature, 'scope binding is independent of chrome metadata');
  first.patch({workbenchTitle: 'Updated', workbenchShellScope: 'second'});
  f.flushMutations();
  assert.equal(f.changes.at(-1).data.workbenchTitle, 'Updated');
  assert.deepEqual(f.tokens, ['first', 'second']);
  first.patch({accentColor: 'amber'});
  f.flushMutations();
  assert.equal(f.changes.at(-1).data.accentColor, 'amber', 'a page accent reset notifies without changing the default');
  assert.deepEqual(f.tokens, ['first', 'second']);

  first.patch({workbenchPage: undefined});
  f.flushMutations();
  assert.equal(f.changes.at(-1).element, null, 'loss of the marker attribute removes the snapshot');
  first.patch({workbenchPage: 'tasks'});
  f.flushMutations();
  assert.equal(f.changes.at(-1).element, first);
  f.host.remove(f.root);
  f.flushMutations();
  assert.equal(f.changes.at(-1).element, null);
  assert.equal(f.changes.at(-1).data.workbenchPage, undefined);
  f.host.append(f.root);
  f.flushMutations();
  assert.equal(f.changes.at(-1).element, first);
  assert.deepEqual(f.tokens, ['first', 'second'], 'dedup survives both forms of temporary marker removal');

  const nextRoot = f.node('phx-next', {phxMain: ''});
  const next = f.marker({workbenchPage: 'projects', workbenchShellScope: 'third'});
  f.host.remove(f.root);
  nextRoot.append(next);
  f.host.append(nextRoot);
  const before = f.changes.length;
  f.flushMutations();
  assert.equal(f.changes.length, before + 1, 'a replacement batch emits only the committed snapshot');
  assert.equal(f.changes.at(-1).element, next);
  assert.deepEqual(f.tokens, ['first', 'second', 'third']);
  bridge.destroy();
});

test('unconnected or empty tokens are ignored, and reconnect binds only a fresh committed token', () => {
  const f = fixture();
  const marker = f.marker();
  f.root.append(marker);
  const bridge = f.bridge();
  bridge.syncPage();
  for (const token of [undefined, '', '   ']) {
    marker.patch({workbenchShellScope: token});
    f.flushMutations();
  }
  assert.deepEqual(f.tokens, []);
  marker.patch({workbenchShellScope: 'initial'});
  f.flushMutations();
  assert.deepEqual(f.tokens, ['initial']);

  bridge.disconnected();
  bridge.reconnected();
  assert.deepEqual(f.tokens, ['initial'], 'the prior transport token is not replayed');
  bridge.disconnected();
  marker.patch({workbenchShellScope: 'not-current-at-rejoin'});
  f.flushMutations();
  marker.patch({workbenchShellScope: 'next-transport'});
  assert.deepEqual(f.tokens, ['initial']);
  bridge.reconnected();
  f.flushMutations();
  assert.deepEqual(f.tokens, ['initial', 'next-transport'], 're-read the current DOM, not a queued token');
  bridge.destroy();
});

test('legacy frames retain attached metadata fallback but do not open a detached scope channel', () => {
  const f = fixture({detached: false});
  const bridge = f.bridge();
  bridge.syncPage();
  assert.equal(f.changes.at(-1).data.workbenchTitle, 'Shell title');
  const marker = f.node('attached-page-fixture', {workbenchPage: 'tasks', workbenchShellScope: 'attached'});
  f.layout.append(marker);
  f.flushMutations();
  assert.equal(f.changes.at(-1).element, marker);
  assert.equal(f.changes.at(-1).data.workbenchTitle, undefined);
  f.layout.remove(marker);
  f.flushMutations();
  assert.equal(f.changes.at(-1).data.workbenchTitle, 'Shell title');
  bridge.syncGeometry();
  assert.deepEqual(f.tokens, []);
  assert.deepEqual(f.observedSizes(), []);
  assert.deepEqual(f.writes, []);
  bridge.destroy();
});

test('geometry mirrors the chrome slot into physical layout-local CSS, without moving the routed DOM', () => {
  const f = fixture();
  const marker = f.marker();
  f.root.append(marker);
  const bridge = f.bridge();
  bridge.syncPage();
  bridge.syncGeometry();
  assert.deepEqual(geometry(f.layout), ['300.5px', '109.5px', '641.25px', '660px']);
  assert.equal(f.layout.dataset.workbenchPagePositioned, 'true');
  assert.equal(f.host.parent, f.layout);
  assert.equal(f.root.parent, f.host);
  assert.equal(marker.parent, f.root);
  assert.deepEqual(f.slot.children, []);
  assert.deepEqual(f.observedSizes(), [f.layout, f.slot]);

  f.writes.length = 0;
  f.reads.length = 0;
  f.resize(f.layout, f.slot);
  f.slot.rect = {...f.slot.rect, top: 155.25, width: 600};
  f.resize(f.slot);
  f.resize(f.layout);
  assert.equal(f.frames.size, 1);
  assert.deepEqual(f.reads, [], 'no rect reads until the shared frame');
  f.flushFrames();
  assert.deepEqual(f.reads, [f.slot.id, f.layout.id]);
  assert.deepEqual(f.writes, [[f.layout.id, PROPS[1], '120.25px'], [f.layout.id, PROPS[2], '600px']]);
  f.writes.length = 0;
  bridge.syncGeometry();
  assert.deepEqual(f.writes, [], 'including the positioned marker, every write is equality-guarded');

  f.slot.rect = {...f.slot.rect, left: 280.5};
  bridge.syncGeometry();
  assert.equal(geometry(f.layout)[0], '268.25px', 'explicit sync sees offsets that can change without a resize');
  bridge.destroy();
});

test('slot replacement, loss, and destroy release geometry and observers without late writes or pushes', () => {
  const f = fixture();
  const bridge = f.bridge();
  bridge.syncPage();
  bridge.syncGeometry();
  f.layout.style.setProperty('--keep', 'anything');
  f.resize(f.slot);
  assert.equal(f.frames.size, 1);
  f.chrome.remove(f.slot);
  // A foreign slot elsewhere in the frame cannot replace the chrome's slot.
  f.root.append(f.node('workbench-page-slot'));
  bridge.syncGeometry();
  assert.equal(f.frames.size, 0, 'explicit shell sizing cancels stale scheduled work');
  assert.deepEqual(f.observedSizes(), [f.layout]);
  assert.deepEqual(geometry(f.layout), ['', '', '', '']);
  assert.equal(f.layout.dataset.workbenchPagePositioned, undefined);

  const replacement = f.node('workbench-page-slot');
  replacement.rect = {left: 4.25, top: 35, width: 100, height: 0};
  f.chrome.append(replacement);
  bridge.syncGeometry();
  assert.deepEqual(geometry(f.layout), ['-8px', '0px', '100px', '0px']);
  assert.deepEqual(f.observedSizes(), [f.layout, replacement]);
  f.resize(replacement);
  assert.equal(f.frames.size, 1);
  const staleFrame = f.frames.values().next().value;
  f.root.append(f.marker({workbenchShellScope: 'too-late'}));
  bridge.destroy();
  bridge.destroy();
  assert.deepEqual(f.observedSizes(), []);
  assert.equal(f.frames.size, 0);
  assert.deepEqual(geometry(f.layout), ['', '', '', '']);
  assert.equal(f.layout.dataset.workbenchPagePositioned, undefined);
  assert.equal(f.layout.style.getPropertyValue('--keep'), 'anything');

  f.writes.length = 0;
  staleFrame();
  f.flushMutations();
  bridge.reconnected();
  bridge.syncGeometry();
  assert.deepEqual(f.writes, []);
  assert.deepEqual(f.tokens, []);
  assert.equal(f.changes.length, 1);
});

test('explicit geometry sync also works without ResizeObserver', () => {
  const f = fixture({resize: false});
  const bridge = f.bridge();
  bridge.syncGeometry();
  assert.deepEqual(geometry(f.layout), ['300.5px', '109.5px', '641.25px', '660px']);
  bridge.destroy();
  assert.deepEqual(geometry(f.layout), ['', '', '', '']);
});
