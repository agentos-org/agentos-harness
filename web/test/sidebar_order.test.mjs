import assert from 'node:assert/strict';
import test from 'node:test';
import { applySidebarOrder, insertSidebarEntry, parseSidebarOrder, threadGroupKey } from '../src/sidebarOrder.ts';

const ids = (items) => items.map((item) => item.id);
const items = ['a', 'b', 'c'].map((id) => ({ id, workspaceId: 'workspace-1' }));

test('moving up and down preserves membership and survives storage round trips', () => {
  const key = threadGroupKey('workspace-1');
  let order = insertSidebarEntry(ids(items), 'c', 'a');
  assert.deepEqual(order, ['c', 'a', 'b']);
  order = insertSidebarEntry(order, 'c', 'b', true);
  assert.deepEqual(order, ['a', 'b', 'c']);
  order = insertSidebarEntry(order, 'a', 'b', true);
  const saved = parseSidebarOrder(JSON.stringify({ threads: { [key]: order }, workspaces: [] }));
  const sorted = applySidebarOrder(items, saved.threads[key], (item) => item.id);
  assert.deepEqual(ids(sorted), ['b', 'a', 'c']);
  assert.ok(sorted.every((item) => item.workspaceId === 'workspace-1'));
  assert.deepEqual(ids(items), ['a', 'b', 'c']);
});

test('inserting from another workspace or Chats uses the exact destination position', () => {
  assert.deepEqual(insertSidebarEntry(['a', 'b'], 'external', 'b'), ['a', 'external', 'b']);
  assert.deepEqual(insertSidebarEntry(['a', 'b'], 'external', 'b', true), ['a', 'b', 'external']);
  assert.deepEqual(insertSidebarEntry([], 'external'), ['external']);
  assert.notEqual(threadGroupKey(null), threadGroupKey('chats'));
});

test('workspace ordering persists and tolerates removed and newly created entries', () => {
  const order = insertSidebarEntry(['w1', 'w2', 'w3'], 'w1', 'w3', true);
  const saved = parseSidebarOrder(JSON.stringify({ workspaces: order }));
  const current = ['new', 'w1', 'w3'].map((id) => ({ id }));
  assert.deepEqual(ids(applySidebarOrder(current, saved.workspaces, (item) => item.id)), ['new', 'w3', 'w1']);
  assert.deepEqual(insertSidebarEntry(order, 'w1', 'w1'), order);
});

test('later activity cannot override manual order in either chat group', () => {
  const saved = ['b', 'a', 'c'];
  const refreshed = [{ id: 'c', updatedAt: 'latest' }, { id: 'a' }, { id: 'b' }];
  assert.deepEqual(ids(applySidebarOrder(refreshed, saved, (item) => item.id)), saved);
});

test('invalid persisted preferences fall back safely', () => {
  for (const raw of ['broken', 'null', '{}']) {
    assert.deepEqual(parseSidebarOrder(raw), { workspaces: [], threads: {} });
  }
  assert.deepEqual(parseSidebarOrder('{"workspaces":["a",4,"a"],"threads":{"chats":false}}'), {
    workspaces: ['a'], threads: { chats: [] },
  });
});
