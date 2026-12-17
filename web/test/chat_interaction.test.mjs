import assert from 'node:assert/strict';
import test from 'node:test';
import {queueBlockReason, requireAcceptedReceipt} from '../src/chatInteraction.ts';

test('only successful or idle conversations automatically advance drafts', () => {
  for (const status of ['idle', 'completed']) assert.equal(queueBlockReason(status, false, true, true), null);
  for (const status of ['queued', 'running', 'waitingForApproval', 'paused', 'failed', 'cancelled']) assert.notEqual(queueBlockReason(status, false, true, true), null);
});
test('failed delivery and incompatible image drafts remain blocked even after completion', () => {
  assert.equal(queueBlockReason('completed', false, true, true, 'offline'), 'delivery');
  assert.equal(queueBlockReason('completed', true, false, true), 'images');
  assert.equal(queueBlockReason('completed', false, true, false), 'model');
});
test('HTTP success alone is insufficient to dismiss a blocking request', () => {
  for (const status of ['accepted', 'queued']) assert.doesNotThrow(() => requireAcceptedReceipt({status}));
  for (const status of ['rejected', 'discarded', 'unknown']) assert.throws(() => requireAcceptedReceipt({status, reason: 'Expired'}), /Expired/);
});

import {deliverQueuedDraft} from '../src/chatInteraction.ts';
test('draft identity is persisted before network delivery and removed only after acknowledgement', async () => {
  const order=[];
  let accept;
  const receipt=new Promise((resolve)=> {accept=resolve;});
  const delivery=deliverQueuedDraft(async()=>{order.push('persist');},()=>{order.push('send');return receipt;},()=>order.push('remove'));
  await Promise.resolve();
  assert.deepEqual(order,['persist','send']);
  accept({status:'queued',runId:'r'});
  await delivery;
  assert.deepEqual(order,['persist','send','remove']);
});
test('lost connection, rejected submission and failed persistence all retain the draft', async () => {
  for (const mode of ['offline','rejected','persist']) {
    let removed=false, sent=false;
    await assert.rejects(deliverQueuedDraft(async()=>{if(mode==='persist')throw new Error('storage');},async()=>{
      sent=true;if(mode==='offline')throw new Error('network');return {status:'rejected',reason:'revision conflict'};
    },()=>{removed=true;}));
    assert.equal(removed,false);
    if(mode==='persist')assert.equal(sent,false);
  }
});
test('a duplicate receipt confirms the previously accepted run without requiring a second execution', async () => {
  let removed=false;
  const receipt=await deliverQueuedDraft(async()=>{},async()=>({status:'duplicate',runId:'original'}),()=>{removed=true;});
  assert.equal(removed,true);assert.equal(receipt.runId,'original');
});
