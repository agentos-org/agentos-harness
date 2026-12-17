import assert from 'node:assert/strict';
import test from 'node:test';
import { confirmRunControl } from '../src/event_stream.ts';
import { applyRunTimelineEvent, applyRunTimelineHistoryEvent, createRunTimeline, pauseRunTimeline, timelineItemDurationMs } from '../src/runTimeline.ts';

test('slow receipt keeps control pending while backend state is observed', async () => {
  let deliver;
  const receipt = new Promise(resolve => { deliver = resolve; });
  let reads = 0, finished = false;
  const result = confirmRunControl(() => receipt, async () => ({status: ++reads === 1 ? 'running' : 'paused'}), 'paused', new AbortController().signal, 0);
  result.then(() => { finished = true; });
  await new Promise(resolve => setTimeout(resolve, 10));
  assert.equal(reads, 2);
  assert.equal(finished, false);
  deliver({status: 'accepted'});
  assert.equal((await result).status, 'paused');
});

test('confirmed pause survives a lost acknowledgement connection', async () => {
  const result = await confirmRunControl(() => Promise.reject(new TypeError('Load failed')),
    async () => ({status: 'paused'}), 'paused', new AbortController().signal, 0);
  assert.equal(result.status, 'paused');
});

test('resume ignores the old pause and confirms a new recovery pause', async () => {
  let reads = 0;
  const result = await confirmRunControl(async () => ({status: 'accepted'}), async () => ({
    status: 'paused', summary: {lastActivityAt: ++reads < 3 ? 'before' : 'after'},
  }), 'running', new AbortController().signal, 0);
  assert.equal(reads, 3);
  assert.equal(result.summary.lastActivityAt, 'after');
});

test('resume confirms waiting for user input without waiting for a running snapshot', async () => {
  let reads = 0;
  const result = await confirmRunControl(async () => ({status: 'accepted'}), async () => ({
    status: ++reads === 1 ? 'paused' : 'waitingForHumanInput',
  }), 'running', new AbortController().signal, 0);
  assert.equal(result.status, 'waitingForHumanInput');
});

test('rejected commands never report pause success', async () => {
  await assert.rejects(confirmRunControl(async () => ({status: 'rejected', reason: 'conflict'}),
    async () => ({status: 'running'}), 'paused', new AbortController().signal, 0), /conflict/);
});

test('historical startup and resumed events cannot reactivate confirmed pause', () => {
  let run = {...createRunTimeline({id: 'r',threadId: 't',promptMessageId:'m',prompt:'Wait',startedAt:'2026-11-04T11:00:00Z'}),
    status:'paused', summary: {status:'paused',lastActivityAt:'2026-11-04T11:10:00Z'}};
  for (const [index, type] of ['run.started','turn.started','run.resumed'].entries()) {
    run = applyRunTimelineHistoryEvent(run, {type, sequence:index+1, timestamp:'2026-11-04T11:01:00Z',data:{}});
    assert.equal(run.status,'paused');
    assert.equal(run.startedAt,'2026-11-04T11:00:00Z');
  }
});

test('a pause confirmed by polling stops an in-flight model request without a pause event', () => {
  const startedAt = '2026-11-04T11:00:00Z';
  const pausedAt = '2026-11-04T11:00:02Z';
  const run = createRunTimeline({id: 'r', threadId: 't', promptMessageId: 'm', prompt: 'Wait', startedAt});
  const requesting = applyRunTimelineEvent(run, {
    type: 'agent.chunk', lifecycle: 'started', sequence: 1, timestamp: startedAt, data: {kind: 'model.request'},
  });
  const summary = {status: 'paused', lastActivityAt: pausedAt, executionDurationMs: 2000};
  const paused = pauseRunTimeline(requesting, pausedAt, summary);
  assert.equal(paused.status, 'paused');
  const model = paused.items.find(item => item.type === 'modelRequest');
  assert.equal(model.status, 'cancelled');
  assert.equal(timelineItemDurationMs(model, Date.parse(pausedAt) + 5000), 2000);
});
