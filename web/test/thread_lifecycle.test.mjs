import assert from 'node:assert/strict';
import test from 'node:test';
import {compareChatRecency, findBlankThread, removeBootstrapPlaceholder, selectStartupChat} from '../src/threadLifecycle.ts';
const blank=(id,workspaceId)=>({id,workspaceId,title:'New session',messages:[],updatedAt:'2026-11-05'});
const draft=(input='')=>({input,images:[],queuedDrafts:[],editingDraft:null});

test('New Session reuses a legacy blank with undefined workspace in Chats',()=>{
  const existing=blank('old',undefined);
  assert.equal(findBlankThread([existing],'other',null,{}),existing);
});
test('selected blank wins and reuse never crosses workspace boundaries',()=>{
  const threads=[blank('one',null),blank('two',null),blank('project','w')];
  assert.equal(findBlankThread(threads,'two',null,{}).id,'two');
  assert.equal(findBlankThread(threads,'two','w',{}).id,'project');
});
test('startup drops only the unused placeholder when server history arrives',()=>{
  const placeholder=blank('bootstrap');
  const local=blank('user-created');
  assert.deepEqual(removeBootstrapPlaceholder([placeholder,local],'bootstrap',['history'],{}),[local]);
  assert.deepEqual(removeBootstrapPlaceholder([placeholder],'bootstrap',[],{}),[placeholder]);
  assert.deepEqual(removeBootstrapPlaceholder([placeholder],'bootstrap',['bootstrap'],{}),[placeholder]);
});
test('draft text, images, queued items and custom names protect conversations',()=>{
  const thread=blank('b');
  for(const snapshot of [draft('unsent'),{...draft(),images:[{}]},{...draft(),queuedDrafts:[{}]},{...draft(),editingDraft:{}}]) {
    assert.equal(findBlankThread([thread],'b',null,{b:snapshot}),undefined);
    assert.deepEqual(removeBootstrapPlaceholder([thread],'b',['history'],{b:snapshot}),[thread]);
  }
  for(const extra of [{customTitle:true},{runSummaries:[{}]},{activeRunId:'r'},{hasPausedRun:true},{queuedCommandCount:1},{messages:[{}]}]) {
    assert.equal(findBlankThread([{...thread,...extra}],'b',null,{}),undefined);
  }
});

test('startup restores the saved chat or falls back to the latest update', () => {
  const chats = [
    {threadId: 'older', updatedAt: '2026-11-05T01:00:00Z'},
    {threadId: 'latest', updatedAt: '2026-11-05T02:00:00Z'},
  ];
  assert.equal(selectStartupChat(chats, 'older'), 'older');
  assert.equal(selectStartupChat(chats, 'deleted'), 'latest');
  assert.equal(selectStartupChat(chats, null), 'latest');
  assert.equal(selectStartupChat([], 'older'), undefined);
});

test('startup and hydrated sidebar rows agree even when checkpoint order is reversed or activity ties', () => {
  const earlier = '2026-11-05T01:00:00Z', later = '2026-11-05T02:00:00Z';
  const rows = [
    {threadId: 'c', chatActivityAt: later, updatedAt: earlier},
    {threadId: 'a', chatActivityAt: earlier, updatedAt: later},
    {threadId: 'b', chatActivityAt: later, updatedAt: earlier},
  ];
  assert.equal(selectStartupChat(rows, null), 'b');
  assert.equal(selectStartupChat(rows, 'a'), 'a');
  const hydrated = rows.map(row => ({id: row.threadId, updatedAt: row.chatActivityAt}));
  assert.deepEqual(hydrated.sort(compareChatRecency).map(row => row.id), ['b', 'c', 'a']);
});
