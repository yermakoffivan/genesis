const {test} = require('node:test');
const assert = require('node:assert/strict');
const {load, store, helpers, url, taskKey, DRAFT, OVERVIEW, timers} = require('./workbench_test_support.cjs');

const TASKS = '/tasks?node=remote&status=running&task=task-1';
const AGENTS = '/agents?node=remote&task=task-1&agent=agent-3#tree';
const COMMIT = '/review/task-1/commit/abcd?node=remote#file-2';

test('task aliases preserve the actual URL and share the same node/task identity', () => {
  const data = {workbenchNode: 'remote', workbenchTask: 'task-1', workbenchPage: 'tasks'};
  assert.equal(helpers.routeTab(url(TASKS), data, false).href, TASKS);
  assert.equal(helpers.routeTab(url(COMMIT), data, false), undefined, 'a stale task patch does not confirm a review');
  data.workbenchPage = 'review';
  assert.equal(helpers.routeTab(url(COMMIT), data, false).href, COMMIT);
  assert.equal(helpers.routeTab(url('/review/task-1'), data, false), undefined, 'node identity is not inferred');
  assert.equal(helpers.historyKey('remote', {workbenchItem: 'task', itemId: 'task-1'}), taskKey('task-1', 'remote'));
  assert.equal(helpers.historyKey('local', {workbenchItem: 'task', itemId: 'task-1'}), taskKey('task-1'));
  assert.equal(helpers.routeTab(url('/review/%E0'), {...data, workbenchNode: ''}, false), undefined);
});

test('focused Agents requires matching page, node and decoded task; global Agents stays outside the task rail', () => {
  const data = {workbenchNode: 'remote', workbenchPage: 'agents', workbenchTask: 'task-1', workbenchTitle: 'My task'};
  const view = helpers.routeTab(url(AGENTS), data, false);
  assert.equal(view.kind, 'task');
  assert.equal(view.id, 'task-1');
  assert.equal(view.href, AGENTS);
  assert.equal(view.title, 'My task');
  for (const overrides of [{workbenchNode: 'other'}, {workbenchPage: 'tasks'}, {workbenchTask: 'task-2'}, {workbenchTask: ''}]) {
    assert.equal(helpers.routeTab(url(AGENTS), {...data, ...overrides}, false), undefined);
  }
  const local = {...data, workbenchNode: '', workbenchTask: 'one+two'};
  assert.equal(helpers.routeTab(url('/agents?node=local&task=one%2Btwo'), local, false).id, 'one+two');
  assert.equal(helpers.routeTab(url('/agents?node=remote&agent=agent-3'), data, false), undefined);
  assert.equal(helpers.routeTab(url('/agents?node=remote&agent=agent-3'), {...data, workbenchTask: ''}, false), null);
});

test('project settings confirm the exact browser route against scoped page metadata', () => {
  const point = 'vct:///workspaces/repo-tools';
  const href = `/projects/settings?node=remote&project=${encodeURIComponent(point)}&panel=rules#rule-3`;
  const route = href.split('#')[0];
  const data = {
    workbenchPage: 'project_settings', workbenchProject: point, workbenchNode: 'remote',
    workbenchRoute: route, workbenchTitle: 'Project settings',
    workbenchTask: 'old-task', workbenchSession: 'old-session', workbenchDraft: 'old-draft',
  };
  const view = helpers.routeTab(url(href), data, true);
  assert.deepEqual({...view}, {kind: 'settings', id: '', node: 'remote', projectScope: point, href, title: 'Project settings'});
  const alias = {...data, workbenchProject: '/resolved/path', workbenchProjectPoint: point, workbenchPage: 'project-settings'};
  assert.equal(helpers.routeTab(url(href), alias, false).projectScope, point);
  assert.equal(helpers.routeTab(url(href), {...data, workbenchRoute: undefined}, false).href, href);
  assert.equal(helpers.routeTab(url(route + '#rule-4'), data, false).href, route + '#rule-4', 'hash is browser-only');

  for (const overrides of [
    {workbenchPage: 'dashboard', workbenchRoute: undefined},
    {workbenchProject: '', workbenchProjectPoint: 'other'},
    {workbenchProject: 'other'},
    {workbenchNode: ''},
    {workbenchRoute: route.replace('node=remote&', '') + '&node=remote'},
    {workbenchRoute: route + '#rule-3'},
    {workbenchRoute: 'https://example.test' + route},
  ]) {
    assert.equal(helpers.routeTab(url(href), {...data, ...overrides}, false), undefined, JSON.stringify(overrides));
  }
  assert.equal(helpers.routeTab(url('/settings?project=repo'), {workbenchPage: 'settings'}, false), null);
  assert.equal(helpers.routeTab(url(OVERVIEW), {...data, workbenchRoute: undefined}, false), undefined);
});

test('settings require a usable URL identity, with an omitted node identifying local', () => {
  const point = 'vct:///workspaces/repo-tools';
  const data = {workbenchPage: 'project_settings', workbenchProject: point, workbenchNode: ''};
  const encoded = encodeURIComponent(point);
  const local = `/projects/settings?project=${encoded}`;
  const draftHref = DRAFT.replace('%2Frepo', encoded);
  assert.equal(helpers.defaultDraftHref(url(local), {...data, workbenchDefaultDraft: draftHref}, false), null,
    'even an empty settings rail must not auto-open a valid default draft');
  for (const href of [local, local + '&node=local']) {
    const view = helpers.routeTab(url(href), data, false);
    assert.deepEqual({...view}, {kind: 'settings', id: '', node: '', projectScope: point, href, title: undefined});
  }
  for (const href of [
    '/projects/settings', local + `&project=${encodeURIComponent(point)}`, local + '&node=remote',
    local + '&node=local&node=local', '/projects/settings?project=%ZZ',
  ]) {
    assert.equal(helpers.routeTab(url(href), data, false), undefined, href);
  }
});

test('only a confirmed page with an exact, usable point and checkout may combine scopes', () => {
  const point = 'vct:///workspaces/pair';
  const other = 'vct:///workspaces/other';
  const project = scope => `project=${encodeURIComponent(scope)}`;
  const data = {workbenchPage: 'dashboard', workbenchNode: 'remote', workbenchProject: 'C:\\checkout',
    workbenchProjectPoint: point};
  const mapping = (href, overrides = {}) => {
    const page = {...data, ...overrides};
    const route = url(href);
    return helpers.confirmedProjectMapping(route, page, helpers.routeTab(route, page, false));
  };
  const overview = `/projects?node=remote&${project(point)}`;
  assert.deepEqual({...mapping(overview)}, {node: 'remote', path: 'C:\\checkout', point});
  assert.equal(mapping('/projects?node=remote&' + project(other)), null, 'same checkout does not identify a different point');
  assert.equal(mapping(overview + '&' + project(other)), null, 'an ambiguous query cannot authorize a join');
  assert.equal(mapping(overview, {workbenchNode: 'other'}), null);
  assert.equal(mapping(overview, {workbenchProjectPoint: undefined}), null);
  assert.equal(mapping(overview, {workbenchProject: point}), null, 'the point is not a resolved checkout');
  const draft = `/assistant?node=remote&wb_draft=draft&wb_${project(other)}`;
  assert.equal(mapping(draft, {workbenchPage: 'assistant', workbenchDraft: 'draft'}), null,
    'a different point draft cannot borrow the active checkout mapping');
});

test('only navigation within the Projects root uses a LiveView patch', () => {
  const settings = '/projects/settings?node=remote&project=vct%3A%2F%2F%2Fworkspaces%2Frepo#config';
  for (const [from, page] of [['/', 'dashboard'], [OVERVIEW, 'dashboard'], [settings, 'project_settings']]) {
    for (const to of ['/', '/projects?project=%2Fother&wb_task=1', settings]) {
      assert.equal(helpers.navigationKind(url(from), to, page), 'patch', `${from} → ${to}`);
    }
    for (const to of [TASKS, AGENTS, COMMIT, DRAFT, '/settings', '/dashboard']) {
      assert.equal(helpers.navigationKind(from, to, page), 'redirect', `${from} → ${to}`);
      assert.equal(helpers.navigationKind(to, from), 'redirect', `${to} → ${from}`);
    }
  }
  assert.equal(helpers.navigationKind(settings, OVERVIEW), 'patch');
  assert.equal(helpers.navigationKind(settings, OVERVIEW, 'tasks'), 'redirect', 'an outgoing non-Projects layout cannot patch');
  assert.equal(helpers.navigationKind(TASKS, '/tasks?task=task-2'), 'redirect');
  assert.equal(helpers.navigationKind(DRAFT, '/assistant?session=s1'), 'redirect');
  assert.equal(helpers.navigationKind(url(settings), 'https://evil.test/projects'), 'redirect');
  assert.equal(helpers.navigationKind(url(settings), 'http://['), 'redirect');
});

test('generated rail and overflow links update their LiveView mode as the source root changes', () => {
  const href = '/projects/settings?node=remote&project=vct%3A%2F%2F%2Fworkspaces%2Frepo#config';
  const location = {href: url(OVERVIEW).href};
  const element = () => ({dataset: {}, classList: {toggle() {}}, setAttribute() {}, contains: () => false,
    querySelector: () => null, append(...children) { this.children = children; },
    replaceChildren(...children) { this.children = children; }});
  const rail = element(), overflow = element();
  const anchors = () => [rail.children[0].children[0], overflow.children[0]];
  const {railMethods} = load('workbench_rail', '{railMethods}', {...store, ...helpers, location,
    document: {createElement: element}});
  const context = {
    el: {dataset: {}, querySelector: selector => selector === '#workbench-tabs' ? rail : overflow},
    layoutRoot() { return this.el; },
    railActiveKey: () => null, railTabs: () => [{key: 'settings', kind: 'settings', href, title: 'Project settings'}],
    syncTabOverflow() {}, syncTabRailHints() {}, paintPending() {},
  };
  for (const [from, mode] of [[OVERVIEW, 'patch'], [TASKS, 'redirect'], [href, 'patch']]) {
    location.href = url(from).href;
    railMethods.renderTabs.call(context);
    railMethods.renderOverflowTabs.call(context);
    for (const anchor of anchors()) {
      assert.equal(anchor.href, href);
      assert.equal(anchor.dataset.phxLink, mode);
      assert.equal(anchor.dataset.phxLinkState, 'push');
    }
  }
});

test('the only default is the exact server-supplied scoped draft on an empty ready overview', () => {
  const data = {workbenchPage: 'dashboard', workbenchProject: '/repo', workbenchDefaultDraft: DRAFT};
  assert.equal(helpers.defaultDraftHref(url(OVERVIEW), data, false), DRAFT);
  assert.equal(helpers.defaultDraftHref(url(OVERVIEW), data, true), null);
  for (const suffix of ['&wb_home=1', '&wb_task=1', '&resume_from=a', '&starting_commit=abc', '&node=remote']) {
    assert.equal(helpers.defaultDraftHref(url(OVERVIEW + suffix), data), null);
  }
  for (const path of ['/tasks?task=task-1', '/review/task-1', '/assistant?session=s1', DRAFT, '/projects?project=/other']) {
    assert.equal(helpers.defaultDraftHref(url(path), data), null, path);
  }
  for (const href of [null, '//evil.test' + DRAFT, '/assistant?session=s1', DRAFT + '&node=remote', DRAFT + '&wb_project=/other']) {
    assert.equal(helpers.defaultDraftHref(url(OVERVIEW), {...data, workbenchDefaultDraft: href}), null);
  }
  const workspace = 'vct:///workspaces/pair';
  const href = DRAFT.replace('%2Frepo', encodeURIComponent(workspace)) + '&node=remote';
  const ready = {...data, workbenchNode: 'remote', workbenchProject: '', workbenchDefaultDraft: href};
  assert.equal(helpers.defaultDraftHref(url(`/projects?project=${encodeURIComponent(workspace)}&node=remote`), ready), href);
});

test('activation survives ignored events, rejects stale route updates and expires without focus', () => {
  const clock = timers();
  const state = helpers.navigationState({setTimer: clock.setTimeout, clearTimer: clock.clearTimeout});
  let paints = 0;
  const repaint = () => paints++;
  state.request(TASKS, 'task', 'focus', repaint);
  assert.equal(state.confirm(TASKS, 'task'), null, 'URL and key alone cannot confirm in-flight navigation');
  state.request(COMMIT, 'task', 'focus', repaint);
  state.start(TASKS, repaint); // queued loading-start from the superseded request
  state.commit(TASKS); // stale patch or redirect
  assert.equal(state.pending.href, COMMIT);
  assert.equal(state.confirm(TASKS, 'task'), null);
  state.commit(COMMIT);
  assert.equal(state.confirm(COMMIT, 'other'), null);
  assert.equal(state.confirm(COMMIT, 'task').focus, 'focus');
  assert.equal(state.confirm(COMMIT, 'task'), null);
  state.request(TASKS, 'task', 'focus', repaint);
  clock.expire();
  assert.equal(state.pending, null);
  assert.equal(paints, 1);
});

test('a later announced navigation or traversal can reopen a closed exact route', () => {
  const clock = timers();
  const state = helpers.navigationState({setTimer: clock.setTimeout, clearTimer: clock.clearTimeout});
  const key = taskKey('task-1', 'remote');
  const repaint = () => {};
  for (const reopen of [() => state.start(COMMIT, repaint, true), () => state.traverse(COMMIT)]) {
    state.request(COMMIT, key, null, repaint);
    state.cancelPending(key);
    state.start(COMMIT, repaint);
    state.commit(COMMIT);
    assert.equal(state.isClosed(COMMIT, key), true);
    assert.equal(state.isClosed(TASKS, key), false);
    reopen();
    assert.equal(state.isClosed(COMMIT, key), false);
  }
});

test('Back cancels activation and suppresses default drafts; failed defaults are one-shot per entry', () => {
  const clock = timers();
  const state = helpers.navigationState({setTimer: clock.setTimeout, clearTimer: clock.clearTimeout});
  assert.equal(state.claimDefault(OVERVIEW, '/repo'), true);
  assert.equal(state.claimDefault(OVERVIEW, '/repo'), false);
  state.request(DRAFT, 'draft', null, () => {});
  state.traverse(OVERVIEW);
  state.start(DRAFT, () => {}); // delayed loading start from before Back
  assert.equal(state.moving, null);
  assert.equal(state.confirm(DRAFT, 'draft'), null);
  assert.equal(state.claimDefault(OVERVIEW, '/repo'), false);
  const canonical = '/projects?node=local&project=/repo';
  state.commit(canonical); // server-only URL normalization is still a Back landing
  assert.equal(state.claimDefault(canonical, '/repo'), false);
  state.commit('/tasks');
  state.commit(OVERVIEW);
  assert.equal(state.claimDefault(OVERVIEW, '/repo'), true);
});
