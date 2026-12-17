import assert from 'node:assert/strict';
import test from 'node:test';
import { createRunTimeline, applyRunTimelineEvent } from '../src/runTimeline.ts';
const fresh = () => createRunTimeline({id:'r', threadId:'t', promptMessageId:'p', prompt:'go'});
const event = (sequence, type, data) => ({eventId:`e${sequence}`, sequence, threadId:'t', runId:'r', timestamp:'2026-11-04T07:22:40Z', type, lifecycle:'delta', data});
test('live and replayed decisions and text are applied once', () => {
  let run = fresh();
  const decision = event(3, 'context.selected', {toolSelection:{selector:'system_one', used:true}});
  run = applyRunTimelineEvent(run, decision);
  run = applyRunTimelineEvent(run, decision);
  const delta = event(4, 'agent.chunk', {kind:'reasoning', text:'checking'});
  run = applyRunTimelineEvent(run, delta);
  run = applyRunTimelineEvent(run, delta);
  assert.equal(run.items.filter(i => i.type === 'systemDecision').length, 1);
  assert.equal(run.items.find(i => i.type === 'reasoning').content, 'checking');
});
test('unseen older events survive overlapping replay and ranges merge', () => {
  let run = fresh();
  for (const seq of [5, 3, 4, 3, 5]) run = applyRunTimelineEvent(run, event(seq, 'context.selected', {toolSelection:{selector:'system_one', used:true}}));
  assert.equal(run.items.length, 3);
  assert.deepEqual(run.appliedSequenceRanges, [[3,5]]);
});
test('safe point cancellation is not rendered as an execution failure', () => {
  const run = applyRunTimelineEvent(fresh(), event(1,'agent.error',{message:'The run was cancelled at an execution safe point'}));
  assert.equal(run.items.filter(i => i.type === 'error').length, 0);
});
