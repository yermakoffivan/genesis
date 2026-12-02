const {test} = require('node:test');
const assert = require('node:assert/strict');
const {load} = require('./workbench_test_support.cjs');

function fixture({detached = true} = {}) {
  const mutations = new Set();
  const changes = [], tokens = [];
  const window = new EventTarget();
  const location = new URL('https://example.test/tasks');

  class MutationObserver {
    constructor(callback) { this.callback = callback; this.records = []; }
    observe(target, options) { Object.assign(this, {target, options}); mutations.add(this); }
    disconnect() { mutations.delete(this); this.records.length = 0; }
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
    return {
      id, dataset: {...dataset}, parent: null, children: [],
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
    };
  }

  const api = load('workbench_page', '{readWorkbenchPage, createWorkbenchPageBridge}', {MutationObserver});
  const layout = node('app-layout', {
    workbenchPage: 'legacy', workbenchTitle: 'Shell title', workbenchProject: '/shell',
    workbenchShellScope: 'not-a-page-token', workbenchHistoryScopePending: 'true',
    workbenchAccentDefault: 'blue', workbenchClose: 'Close tab',
  });
  const shell = node('workbench-shell');
  const chrome = node('workbench-chrome');
  shell.append(chrome);
  const host = node('workbench-page-host');
  const root = node('phx-routed', {phxMain: ''});
  host.append(root);
  if (detached) layout.append(host);
  layout.append(shell);

  return {
    ...api, layout, host, root, shell, chrome, node, changes, tokens, window, location,
    marker(data = {}) { return node('workbench-page', {workbenchPage: 'tasks', ...data}); },
    bridge() {
      return api.createWorkbenchPageBridge({layout, onChange: page => changes.push(page), sendScope: token => tokens.push(token)});
    },
    flushMutations() {
      for (const observer of mutations) {
        const records = observer.records.splice(0);
        if (records.length) observer.callback(records);
      }
    },
  };
}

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
  assert.equal(next.parent, nextRoot, 'the marker stays with its routed LiveView');
  assert.equal(nextRoot.parent, f.host, 'the route stays inside the static host');
  assert.equal(f.chrome.parent, f.shell, 'chrome stays with its independent LiveView');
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
  assert.deepEqual(f.tokens, []);
  bridge.destroy();
});

test('destroy disconnects the committed page observer and prevents later scope pushes', () => {
  const f = fixture();
  const first = f.marker({workbenchShellScope: 'initial'});
  f.root.append(first);
  const bridge = f.bridge();
  bridge.syncPage();

  first.patch({workbenchShellScope: 'queued'});
  bridge.destroy();
  bridge.destroy();
  f.root.append(f.marker({workbenchShellScope: 'late'}));
  f.flushMutations();
  bridge.reconnected();
  bridge.syncPage();
  assert.deepEqual(f.tokens, ['initial']);
  assert.equal(f.changes.length, 1);
});
