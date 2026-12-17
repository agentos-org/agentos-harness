import assert from 'node:assert/strict';
import test from 'node:test';
import { applyRunTimelineEvent, createRunTimeline, reconcileRunSummary, runDurationMs, timelineItemDurationMs } from '../src/runTimeline.ts';

function newRun() {
  return createRunTimeline({id: 'r', threadId: 't', promptMessageId: 'm', prompt: 'Continue', startedAt: '2026-10-25T02:00:00Z'});
}
function event(type, data, sequence) {
  return {type, data, sequence, eventId: 'event-'+sequence, threadId: 't', runId: 'r', lifecycle: 'info'};
}

test('paused duration freezes across reload and resume excludes the waiting gap', () => {
  let run = {...newRun(), status: 'paused', summary: {
    executionDurationMs: 755000, executionActiveSince: null,
    lastActivityAt: '2026-10-25T04:00:00Z',
  }};
  assert.equal(runDurationMs(run, Date.parse('2026-10-25T05:00:00Z')), 755000);
  assert.equal(runDurationMs(run, Date.parse('2026-10-26T05:00:00Z')), 755000);
  run = applyRunTimelineEvent(run, {...event('run.resumed', {
    executionDurationMs: 755000, executionActiveSince: '2026-10-25T05:00:00Z',
  }, 1), timestamp: '2026-10-25T05:00:00Z'});
  assert.equal(runDurationMs(run, Date.parse('2026-10-25T05:01:00Z')), 815000);
  run = applyRunTimelineEvent(run, {...event('run.paused', {
    executionDurationMs: 815000, executionActiveSince: null,
  }, 2), timestamp: '2026-10-25T05:01:00Z'});
  assert.equal(runDurationMs(run, Date.parse('2026-10-26T05:01:00Z')), 815000);
  assert.equal(runDurationMs(JSON.parse(JSON.stringify(run)), Date.parse('2026-10-27T05:01:00Z')), 815000);
});

test('new summary replaces an older timing event after polling settles the run', () => {
  const run = {...newRun(), status: 'completed', executionDurationMs: 0,
    executionActiveSince: '2026-10-25T02:00:00Z', executionTimingAt: '2026-10-25T02:00:00Z',
    summary: {executionDurationMs: 60000, executionActiveSince: null, lastActivityAt: '2026-10-25T02:01:00Z'}};
  assert.equal(runDurationMs(run, Date.parse('2026-10-26T02:00:00Z')), 60000);
});


test('a paused snapshot with accrued time wins over stale zero timing', () => {
  const run = {...newRun(), status: 'paused', executionDurationMs: 0,
    executionActiveSince: '2026-10-25T02:00:00Z', executionTimingAt: '2026-10-25T02:15:00Z',
    summary: {executionDurationMs: 900000, executionActiveSince: null}};
  assert.equal(runDurationMs(run, Date.parse('2026-10-26T02:00:00Z')), 900000);
});

test('pause or stop cannot reset accrued live duration to zero', () => {
  for (const type of ['run.paused', 'run.cancelled']) {
    let run = applyRunTimelineEvent(newRun(), {...event('run.started', {
      executionDurationMs: 0, executionActiveSince: '2026-10-25T02:00:00Z',
    }, 1), timestamp: '2026-10-25T02:00:00Z'});
    run = applyRunTimelineEvent(run, {...event(type, {
      executionDurationMs: 0, executionActiveSince: null,
    }, 2), timestamp: '2026-10-25T02:15:00Z'});
    assert.equal(runDurationMs(run, Date.parse('2026-10-26T02:00:00Z')), 900000);
  }
});

test('only active timeline entries accrue time when an end time is missing', () => {
  const startedAt = '2026-10-25T02:00:00Z';
  const later = Date.parse('2026-10-25T02:01:00Z');
  const active = {status: 'running', startedAt};
  assert.equal(timelineItemDurationMs(active, later), 60000);
  assert.equal(timelineItemDurationMs(active, later + 1000), 61000);

  for (const status of ['success', 'error', 'cancelled']) {
    assert.equal(timelineItemDurationMs({status, startedAt}, later), undefined);
    assert.equal(timelineItemDurationMs({status, startedAt}, later + 1000), undefined);
    const finished = {status, startedAt, finishedAt: '2026-10-25T02:00:05Z'};
    assert.equal(timelineItemDurationMs(finished, later), 5000);
    assert.equal(timelineItemDurationMs(finished, later + 1000), 5000);
  }
});

test('an older running summary cannot overwrite a newer pause event', () => {
  let run = applyRunTimelineEvent(newRun(), {...event('run.started', {
    executionDurationMs: 0, executionActiveSince: '2026-10-25T02:00:00Z',
  }, 1), timestamp: '2026-10-25T02:00:00Z'});
  run = applyRunTimelineEvent(run, {...event('run.paused', {
    executionDurationMs: 60000, executionActiveSince: null, autoResumePending: false,
  }, 2), timestamp: '2026-10-25T02:01:00Z'});
  const stale = {runId: 'r', status: 'running', lastActivityAt: '2026-10-25T02:00:59Z'};
  const recovered = reconcileRunSummary(run, stale, 'running');
  assert.equal(recovered.status, 'paused');
  assert.equal(recovered.continuationPending, false);
  assert.equal(recovered.stale, true);

  const resumed = reconcileRunSummary(run, {
    ...stale, lastActivityAt: '2026-10-25T02:01:05Z',
  }, 'running');
  assert.equal(resumed.status, 'running');
  assert.equal(resumed.stale, false);
});
