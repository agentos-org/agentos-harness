import assert from 'node:assert/strict';
import test from 'node:test';
import { anchoredMenuPosition, composerModelMenuSize, composerModelSubmenuGap, composerModelSubmenuTop } from '../src/anchoredMenu.ts';

test('menu below a folded run stays within the viewport', () => {
  assert.deepEqual(anchoredMenuPosition({right: 900, top: 240, bottom: 268}, {width: 208, height: 44}, {width: 1000, height: 600}), {left: 692, top: 272});
});
test('menu flips above the trigger when the lower edge has no space', () => {
  assert.deepEqual(anchoredMenuPosition({right: 900, top: 550, bottom: 578}, {width: 208, height: 44}, {width: 1000, height: 600}), {left: 692, top: 502});
});
test('right and left viewport edges constrain the menu position', () => {
  for (const right of [30, 1030]) {
    const p = anchoredMenuPosition({right, top: 20, bottom: 48}, {width: 208, height: 44}, {width: 1000, height: 600});
    assert.ok(p.left >= 8 && p.left + 208 <= 992);
  }
});

test('a long model menu stays below the conversation header', () => {
  const menuBottom = 730;
  const boundary = { top: 72, right: 1200 };
  const size = composerModelMenuSize(362, menuBottom, boundary);
  assert.equal(size.width, 672);
  assert.equal(menuBottom - size.maxHeight, boundary.top + 8);
});

test('the model menu contracts with the conversation pane', () => {
  assert.deepEqual(composerModelMenuSize(362, 430.4, { top: 84, right: 790 }), {
    width: 404,
    maxHeight: 338,
  });
  assert.equal(composerModelMenuSize(362, 89, { top: 84, right: 790 }).maxHeight, 0);
});

test('a side submenu fits beside the primary menu and narrower panes use one full-width menu', () => {
  const wide = composerModelMenuSize(362, 730, { top: 72, right: 1200 }, true);
  assert.equal(wide.submenuWidth, 320);
  assert.equal(362 + wide.width + composerModelSubmenuGap + wide.submenuWidth, 1200 - 24);
  assert.deepEqual(composerModelMenuSize(362, 730, { top: 72, right: 1000 }, true), {
    width: 320, maxHeight: 650, submenuWidth: 288,
  });
  assert.deepEqual(composerModelMenuSize(362, 730, { top: 72, right: 999 }, true), {
    width: 613, maxHeight: 650,
  });
});

test('a submenu near the lower edge moves up without passing the header', () => {
  const bounds = { top: 72, bottom: 730 };
  assert.equal(composerModelSubmenuTop(200, 240, bounds), 200);
  assert.equal(composerModelSubmenuTop(685, 240, bounds), 490);
  assert.equal(composerModelSubmenuTop(685, 650, bounds), 80);
});
