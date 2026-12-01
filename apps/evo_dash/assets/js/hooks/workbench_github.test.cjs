// Run with: node --test apps/evo_dash/assets/js/hooks/workbench_github.test.cjs
//
// Exercises the PURE push-target resolution of workbench_github.js — "which
// selector should the footer Issues click push to, and is that push worth
// making?" — without a browser bundle. The DOM half (the single click
// listener on `this.el`, `pushEventTo`) has no decision of its own; it only
// executes the decisions pinned here.
//
// Matching the workbench_panel.test.cjs / list_enter.test.cjs convention: the
// block between the source's markers is sliced out and run through node:vm,
// so the real shipped code is what is measured.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const vm = require('node:vm');

const src = readFileSync(`${__dirname}/workbench_github.js`, 'utf8');
const start = src.indexOf('// --- WorkbenchGitHub: pure push-target resolution');
// Searched from `start`: the file's header comment also opens with the hook
// marker, and only the closing marker ends the pure block.
const end = src.indexOf('// WorkbenchGitHub hook:', start);
assert.ok(start !== -1 && end > start, 'pure push-target block not found in workbench_github.js');

const {githubPushTarget, shouldPush} = vm.runInContext(
  `${src.slice(start, end)}\n({githubPushTarget, shouldPush});`,
  vm.createContext({}),
);

const OWNER = '#workbench-github-owner';

test('a valid data-github-push-target selector passes through unchanged', () => {
  assert.equal(githubPushTarget({githubPushTarget: OWNER}), OWNER);
});

test('an empty attribute resolves to no target', () => {
  assert.equal(githubPushTarget({githubPushTarget: ''}), null);
});

test('a whitespace-only attribute resolves to no target', () => {
  for (const blank of [' ', '\t', '\n  ', '   \t\n ']) {
    assert.equal(githubPushTarget({githubPushTarget: blank}), null, JSON.stringify(blank));
  }
});

test('whitespace around a valid selector is trimmed', () => {
  assert.equal(githubPushTarget({githubPushTarget: `  ${OWNER}\n`}), OWNER);
  assert.equal(githubPushTarget({githubPushTarget: `\t${OWNER} `}), OWNER);
});

test('a missing, undefined or non-string attribute resolves to no target', () => {
  const missing = [{}, {githubPushTarget: undefined}, {githubPushTarget: null},
    {githubPushTarget: 7}, {githubPushTarget: {}}, {githubPushTarget: [OWNER]},
    {githubPushTarget: true}, null, undefined, 'githubPushTarget', 7];
  for (const dataset of missing) {
    assert.equal(githubPushTarget(dataset), null, JSON.stringify(dataset));
  }
});

test('the snake_case spelling is accepted defensively, camelCase wins', () => {
  assert.equal(githubPushTarget({github_push_target: OWNER}), OWNER);
  assert.equal(
    githubPushTarget({githubPushTarget: '#owner', github_push_target: '#other'}),
    '#owner',
    'the documented camelCase key is authoritative',
  );
});

test('the click decision refuses without a resolved target', () => {
  const doc = {querySelector: () => ({})};
  assert.equal(shouldPush({target: null, doc}), false);
  assert.equal(shouldPush({target: undefined, doc}), false);
  assert.equal(shouldPush({target: '', doc}), false);
  assert.equal(shouldPush({target: '   ', doc}), false);
  // No document to resolve against is also a refusal, never a push.
  assert.equal(shouldPush({target: OWNER}), false);
  assert.equal(shouldPush({target: OWNER, doc: null}), false);
  assert.equal(shouldPush({target: OWNER, doc: {}}), false);
  assert.equal(shouldPush(), false);
});

test('the click decision refuses when the selector matches nothing', () => {
  assert.equal(shouldPush({target: OWNER, doc: {querySelector: () => null}}), false);
});

test('the click decision allows the push when the owner exists in the document', () => {
  const seen = [];
  const doc = {querySelector: selector => (seen.push(selector), {id: 'workbench-github-owner'})};
  assert.equal(shouldPush({target: OWNER, doc}), true);
  assert.deepEqual(seen, [OWNER], 'the resolved selector is the one queried');
  // Surrounding whitespace is tolerated here too.
  assert.equal(shouldPush({target: ` ${OWNER} `, doc}), true);
});

test('a malformed selector is a refusal, not a thrown click handler', () => {
  const doc = {
    querySelector: () => {
      throw new SyntaxError('not a valid selector');
    },
  };
  assert.equal(shouldPush({target: '##not-a-selector', doc}), false);
});
