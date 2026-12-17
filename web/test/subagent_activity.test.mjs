import assert from 'node:assert/strict';
import test from 'node:test';
import {applyRunTimelineEvent, createRunTimeline, groupRunTimelineItems} from '../src/runTimeline.ts';

test('subagent model and actual selection reason remain attached to execution activity', () => {
  let run = createRunTimeline({id: 'run', threadId: 'thread', promptMessageId: 'message', prompt: 'Review'});
  const send = (sequence, type, data, lifecycle = 'completed', callId = 'delegate') => {
    run = applyRunTimelineEvent(run, {eventId: `e${sequence}`, threadId: 'thread', runId: 'run',
      sequence, timestamp: `2026-10-25T00:00:0${sequence}Z`, type, lifecycle, callId, data});
  };
  send(1, 'tool.started', {toolId: '__harness_subagent', functionName: 'harness_delegate_task', arguments: {task: 'Review'}} , 'started');
  send(2, 'model.selected', {subagent: true, modelId: 'worker', modelName: 'Review model', reason: 'Enough context', task: 'Review'});
  // Child providers can reuse the parent's call ID; activity remains distinct.
  send(3, 'tool.started', {toolId: 'reader', functionName: 'read_file', subagentCallId: 'delegate'}, 'started');
  send(4, 'tool.completed', {toolId: 'reader', functionName: 'read_file', subagentCallId: 'delegate'});
  send(5, 'tool.completed', {toolId: '__harness_subagent', functionName: 'harness_delegate_task', result: {output: 'done'}});
  send(6, 'skill.activated', {records: []});
  const item = run.items.find((entry) => entry.functionName === 'harness_delegate_task');
  assert.equal(item.status, 'success');
  assert.equal(item.value.modelName, 'Review model');
  assert.equal(item.value.reason, 'Enough context');
  assert.equal(run.items.filter((entry) => entry.type === 'toolCall').length, 2);
  assert.equal(groupRunTimelineItems(run.items).find((row) => row.kind === 'activityGroup').items.includes(item), true);
});
