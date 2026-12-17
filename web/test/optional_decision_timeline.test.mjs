import assert from 'node:assert/strict';
import test from 'node:test';
import { createRunTimeline, applyRunTimelineEvent, applyVerificationSnapshot } from '../src/runTimeline.ts';

function project(type, data) {
  return applyRunTimelineEvent(createRunTimeline({
    id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Search',
  }), {
    eventId: 'event', threadId: 'thread', sequence: 1,
    timestamp: '2026-10-25T02:00:00Z', type, lifecycle: 'completed', data,
  });
}

test('ordinary and legacy unselected decisions add no decision rows', () => {
  for (const data of [
    { classifier: 'heuristic' },
    { classifier: 'heuristic', fallbackReason: 'model_not_selected' },
  ]) assert.equal(project('run.complexity_classified', data).items.length, 0);
  for (const data of [
    {},
    { toolSelection: { selector: 'system_one', used: false, fallbackReason: 'decision_model_not_selected' } },
    { toolSelection: { selector: 'system_one', used: false, fallbackReason: 'disabled_by_user' } },
  ]) assert.equal(project('context.selected', data).items.length, 0);
});

test('actual decisions and attempted decision failures remain visible', () => {
  assert.equal(project('run.complexity_classified', { classifier: 'system_one' }).items.length, 1);
  assert.equal(project('context.selected', {
    toolSelection: { selector: 'system_one', used: false, fallbackReason: 'timeout' },
  }).items.length, 1);
});

test('verification evidence remains visible without committing the run as completed', () => {
  const evidence={status:'unknown',summary:'Missing saved output',checks:[{id:'saved',description:'Report saved',status:'unknown',evidenceRefs:[]}]};
  const run=project('run.verification',evidence);
  assert.notEqual(run.status,'completed');
  assert.equal(run.items[0].content,'verification');
  assert.equal(run.items[0].collapsed,false);
  assert.deepEqual(run.items[0].value,evidence);
});

test('shared decision record preserves fallback and usage as a recommendation', () => {
  const record={purpose:'steering',outcome:'queue',fallbackReason:'timeout',inputTokens:null,outputTokens:null};
  const run=project('decision.recorded',record);
  assert.equal(run.items[0].content,'decisionRecord');
  assert.deepEqual(run.items[0].value,record);
});

test('verification holds final answer readiness until the engine finishes', () => {
  const run = project('agent.done', { output: 'Saved', verificationPending: true });
  assert.equal(run.finalAnswerReady, false);
  assert.equal(run.collapsed, false);
});

test('result snapshot restores missing acceptance evidence without duplicate rows', () => {
  const evidence = {status: 'unknown', summary: 'Check saved output', checks: []};
  const run = applyVerificationSnapshot(createRunTimeline({
    id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Save',
  }), evidence);
  assert.equal(run.items[0].content, 'verification');
  assert.equal(run.items[0].collapsed, false);
  assert.equal(applyVerificationSnapshot(run, evidence), run);
  assert.notEqual(run.status, 'completed');
});

test('a verification snapshot stops the timer while leaving the run unresolved', () => {
  const startedAt = '2026-11-17T08:00:00.000Z';
  const observedAt = '2026-11-17T08:00:05.000Z';
  const evidence = {status: 'unknown', summary: 'Completion could not be verified.', checks: []};
  let run = {...createRunTimeline({
    id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Check', startedAt,
  }), status: 'running'};
  run = applyRunTimelineEvent(run, {
    eventId: 'start', threadId: 'thread', sequence: 1, timestamp: startedAt,
    type: 'run.verification', lifecycle: 'started', data: {phase: 'checking'},
  });

  run = applyVerificationSnapshot(run, evidence, observedAt);
  const verification = run.items.find((item) => item.content === 'verification');
  assert.equal(verification.status, 'error');
  assert.equal(verification.startedAt, startedAt);
  assert.equal(verification.finishedAt, observedAt);
  assert.notEqual(run.status, 'completed');
  assert.equal(applyVerificationSnapshot(run, evidence, '2026-11-17T08:01:00.000Z'), run);
});

test('a terminal explanation clears pending verification without a false pass or error', () => {
  let run = createRunTimeline({id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Check'});
  run = applyRunTimelineEvent(run, {
    eventId: 'start', threadId: 'thread', sequence: 1, timestamp: '2026-11-17T08:00:00.000Z',
    type: 'run.verification', lifecycle: 'started', data: {phase: 'checking'},
  });
  assert.equal(run.items[0].status, 'running');
  run = applyRunTimelineEvent(run, {
    eventId: 'result', threadId: 'thread', sequence: 2, timestamp: '2026-11-17T08:00:01.000Z',
    type: 'run.verification', lifecycle: 'info', data: {phase: 'not_applicable', outcome: 'blocked'},
  });
  assert.equal(run.items.length, 0);
  assert.notEqual(run.status, 'completed');
});

test('verification events retain the checking start time when the result arrives', () => {
  const startedAt = '2026-11-17T08:00:00.000Z';
  const finishedAt = '2026-11-17T08:00:05.000Z';
  let run = createRunTimeline({id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Check'});
  run = applyRunTimelineEvent(run, {
    eventId: 'start', threadId: 'thread', sequence: 1, timestamp: startedAt,
    type: 'run.verification', lifecycle: 'started', data: {phase: 'checking'},
  });
  run = applyRunTimelineEvent(run, {
    eventId: 'result', threadId: 'thread', sequence: 2, timestamp: finishedAt,
    type: 'run.verification', lifecycle: 'info', data: {status: 'unknown', checks: []},
  });
  assert.equal(run.items.length, 1);
  assert.equal(run.items[0].startedAt, startedAt);
  assert.equal(run.items[0].finishedAt, finishedAt);
  assert.equal(run.items[0].status, 'error');
});

test('a late checking event cannot restart a verification already restored from a snapshot', () => {
  const evidence = {status: 'unknown', summary: 'Completion could not be verified.', checks: []};
  const observedAt = '2026-11-17T08:00:05.000Z';
  let run = applyVerificationSnapshot(createRunTimeline({
    id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Check',
  }), evidence, observedAt);
  run = applyRunTimelineEvent(run, {
    eventId: 'late-start', threadId: 'thread', sequence: 1, timestamp: '2026-11-17T08:00:00.000Z',
    type: 'run.verification', lifecycle: 'started', data: {phase: 'checking'},
  });
  assert.equal(run.items.length, 1);
  assert.equal(run.items[0].status, 'error');
  assert.equal(run.items[0].finishedAt, observedAt);
  assert.deepEqual(run.items[0].value, evidence);
});

test('a replayed verdict replaces the snapshot timing and a later check can start', () => {
  const evidence = {status: 'unknown', summary: 'Completion could not be verified.', checks: []};
  const startedAt = '2026-11-17T08:00:00.000Z';
  const finishedAt = '2026-11-17T08:00:04.000Z';
  let run = createRunTimeline({id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Check'});
  run = applyRunTimelineEvent(run, {
    eventId: 'start', threadId: 'thread', sequence: 1, timestamp: startedAt,
    type: 'run.verification', lifecycle: 'started', data: {phase: 'checking'},
  });
  run = applyVerificationSnapshot(run, evidence, '2026-11-17T08:00:05.000Z');
  run = applyRunTimelineEvent(run, {
    eventId: 'result', threadId: 'thread', sequence: 2, timestamp: finishedAt,
    type: 'run.verification', lifecycle: 'info', data: evidence,
  });
  assert.equal(run.items[0].startedAt, startedAt);
  assert.equal(run.items[0].finishedAt, finishedAt);
  run = applyRunTimelineEvent(run, {
    eventId: 'retry', threadId: 'thread', sequence: 3, timestamp: '2026-11-17T08:00:10.000Z',
    type: 'run.verification', lifecycle: 'started', data: {phase: 'checking'},
  });
  assert.equal(run.items[0].status, 'running');
  assert.equal(run.items[0].startedAt, '2026-11-17T08:00:10.000Z');
  assert.equal(run.items[0].finishedAt, undefined);
});
