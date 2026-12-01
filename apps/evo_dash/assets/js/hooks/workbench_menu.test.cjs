// Run with: node --test apps/evo_dash/assets/js/hooks/workbench_menu.test.cjs
//
// The project shortcut context menu splits its geometry and keyboard-index
// decisions into `workbench_menu.js`, so they run through node:vm with NO DOM
// and no hook instance: the shipped module is what is measured.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {load} = require('./workbench_test_support.cjs');
const {placeMenu, nextIndex, itemIndexFor, menuTarget} = load('workbench_menu', '{placeMenu, nextIndex, itemIndexFor, menuTarget}');

const viewport = {width: 1000, height: 800};
const menu = {width: 200, height: 100};
// The module runs in another realm, so its result is copied into a local object
// before a deep comparison (a foreign prototype never deep-equals).
const placed = options => ({...placeMenu(options)});
const at = (x, y) => placed({x, y, ...menu, viewport, margin: 8});

test('a menu overflowing the right edge flips to the cursor left', () => {
  assert.deepEqual(at(900, 10), {left: 700, top: 10});
});

test('a menu overflowing the bottom edge flips above the cursor', () => {
  assert.deepEqual(at(10, 750), {left: 10, top: 650});
});

test('a cursor outside the top-left corner is clamped to the margin', () => {
  assert.deepEqual(at(-20, -30), {left: 8, top: 8});
});

test('a menu that ends exactly at the margin does not flip', () => {
  // 1000 - 200 - 8 and 800 - 100 - 8: the flip test is a STRICT overflow.
  assert.deepEqual(at(792, 692), {left: 792, top: 692});
});

test('a menu larger than the viewport is pinned to the margin', () => {
  assert.deepEqual(placed({x: 400, y: 400, width: 1200, height: 900, viewport, margin: 8}),
    {left: 8, top: 8});
});

test('a missing viewport clamps to the margin floor only', () => {
  assert.deepEqual(placed({x: 900, y: 700, width: 200, height: 100}), {left: 900, top: 700});
  assert.deepEqual(placed({x: -50, y: -50, width: 200, height: 100}), {left: 8, top: 8});
});

test('missing and non-finite inputs coerce to zero', () => {
  assert.deepEqual(placed({x: NaN, y: undefined, width: NaN, height: null, viewport, margin: 8}),
    {left: 8, top: 8});
});

test('nextIndex wraps in both directions', () => {
  assert.equal(nextIndex(2, 3, 1), 0);
  assert.equal(nextIndex(0, 3, -1), 2);
  assert.equal(nextIndex(0, 3, 7), 1);
  assert.equal(nextIndex(1, 3, -5), 2);
});

test('nextIndex starts at the near end from an invalid index', () => {
  assert.equal(nextIndex(-1, 3, 1), 0, 'ArrowDown from nothing lands on the first item');
  assert.equal(nextIndex(-1, 3, -1), 2, 'ArrowUp from nothing lands on the last item');
  assert.equal(nextIndex(5, 3, 1), 0, 'an out-of-range index is not trusted');
  assert.equal(nextIndex(1.5, 3, 1), 0, 'a fractional index is not trusted');
});

test('nextIndex reports -1 for an empty list', () => {
  assert.equal(nextIndex(0, 0, 1), -1);
  assert.equal(nextIndex(-1, 0, -1), -1);
  assert.equal(nextIndex(0, -2, 1), -1);
  assert.equal(nextIndex(0, NaN, 1), -1);
});

test('nextIndex ignores a non-integer or non-finite delta', () => {
  assert.equal(nextIndex(1, 3, 1.9), 2, 'a fractional step truncates toward zero');
  assert.equal(nextIndex(1, 3, NaN), 1);
  assert.equal(nextIndex(2, 3, -0.5), 2);
});

test('itemIndexFor jumps to the ends and leaves every other key alone', () => {
  assert.equal(itemIndexFor('Home', 4), 0);
  assert.equal(itemIndexFor('End', 4), 3);
  assert.equal(itemIndexFor('ArrowDown', 4), -1);
  assert.equal(itemIndexFor('Enter', 4), -1);
});

test('itemIndexFor reports -1 for an empty list', () => {
  assert.equal(itemIndexFor('Home', 0), -1);
  assert.equal(itemIndexFor('End', 0), -1);
  assert.equal(itemIndexFor('End', -1), -1);
});
test('placement never leaves the viewport, whatever the cursor and menu size', () => {
  // A sweep, not a spot check: every landed rectangle stays inside the margins.
  for (const width of [120, 200, 320]) {
    for (const height of [60, 100, 240]) {
      for (let x = -100; x <= 1100; x += 50) {
        for (let y = -100; y <= 900; y += 50) {
          const {left, top} = placed({x, y, width, height, viewport, margin: 8});
          assert.ok(left >= 8 && left + width <= viewport.width - 8 + 1e-9,
            `left  puts a px menu outside the viewport from x=`);
          assert.ok(top >= 8 && top + height <= viewport.height - 8 + 1e-9,
            `top  puts a px menu outside the viewport from y=`);
        }
      }
    }
  }
});
test('placement flips only on a strict overflow and keeps the cursor gap', () => {
  // Exactly fitting against the far margin keeps the cursor position…
  assert.deepEqual(at(792, 692), {left: 792, top: 692});
  // …one pixel further flips to the cursor's left/above edge.
  assert.deepEqual(at(793, 693), {left: 593, top: 593});
});
test('menuTarget reads the row link identity, the point winning over the path', () => {
  const point = 'vct:///workspaces/foo';
  assert.deepEqual(
    {...menuTarget({workbenchProject: point, workbenchProjectPoint: point,
      workbenchProjectName: 'Foo', workbenchNode: 'local'})},
    {workbenchProject: point, workbenchProjectPoint: point,
      workbenchProjectName: 'Foo', workbenchProjectNode: 'local'}
  );
  assert.deepEqual(
    {...menuTarget({workbenchProject: '/repo/foo', workbenchProjectPoint: point,
      workbenchProjectName: 'Foo', workbenchNode: 'remote-1'})},
    {workbenchProject: '/repo/foo', workbenchProjectPoint: point,
      workbenchProjectName: 'Foo', workbenchProjectNode: 'remote-1'},
    'the point is the identity and the path is kept beside it'
  );
});
test('menuTarget falls back to the path for a row that predates points', () => {
  // An older row carries only `data-workbench-project`: both fields resolve to
  // it instead of leaving the settings push with an empty scope.
  assert.deepEqual({...menuTarget({workbenchProject: '/repo/foo'})},
    {workbenchProject: '/repo/foo', workbenchProjectPoint: '/repo/foo',
      workbenchProjectName: '', workbenchProjectNode: ''});
  // …and a point-only row resolves both ways round.
  assert.deepEqual({...menuTarget({workbenchProjectPoint: 'vct:///workspaces/bar'})},
    {workbenchProject: 'vct:///workspaces/bar', workbenchProjectPoint: 'vct:///workspaces/bar',
      workbenchProjectName: '', workbenchProjectNode: ''});
});
test('menuTarget round-trips the menu element and tolerates an absent dataset', () => {
  // The menu copies the resolver's output into its own dataset, whose node key
  // is spelled `workbenchProjectNode`; resolving it again is stable.
  const target = {...menuTarget({workbenchProject: 'vct:///workspaces/foo',
    workbenchProjectPoint: 'vct:///workspaces/foo', workbenchProjectName: 'Foo', workbenchNode: 'local'})};
  assert.deepEqual({...menuTarget(target)}, target);
  assert.deepEqual({...menuTarget()}, {workbenchProject: '', workbenchProjectPoint: '',
    workbenchProjectName: '', workbenchProjectNode: ''});
  assert.deepEqual({...menuTarget(undefined)}, {workbenchProject: '', workbenchProjectPoint: '',
    workbenchProjectName: '', workbenchProjectNode: ''});
  assert.deepEqual({...menuTarget({workbenchProject: '', workbenchProjectPoint: '',
    workbenchProjectName: null, workbenchNode: null})},
    {workbenchProject: '', workbenchProjectPoint: '', workbenchProjectName: '',
      workbenchProjectNode: ''});
});
