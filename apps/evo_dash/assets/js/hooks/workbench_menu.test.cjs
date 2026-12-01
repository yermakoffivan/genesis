// Run with: node --test apps/evo_dash/assets/js/hooks/workbench_menu.test.cjs
//
// The project shortcut context menu splits its geometry and keyboard-index
// decisions into `workbench_menu.js`, so they run through node:vm with NO DOM
// and no hook instance: the shipped module is what is measured.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {load} = require('./workbench_test_support.cjs');
const {placeMenu, nextIndex, itemIndexFor} = load('workbench_menu', '{placeMenu, nextIndex, itemIndexFor}');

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
