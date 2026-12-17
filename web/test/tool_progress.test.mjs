import assert from 'node:assert/strict';
import test from 'node:test';
import {applyRunTimelineEvent, createRunTimeline, toolProgressLabel} from '../src/runTimeline.ts';
import {businessErrorMessage} from '../src/errorPresentation.ts';

const initial = () => createRunTimeline({id: 'execution', threadId: 'thread', promptMessageId: 'message', prompt: 'Export records'});
const event = (type, sequence, data = {}) => ({eventId: `event-${sequence}`, threadId: 'thread', runId: 'run', callId: 'call', sequence,
  timestamp: `2026-11-13T00:00:${String(sequence).padStart(2, '0')}Z`, type, lifecycle: 'info', data});
const started = () => applyRunTimelineEvent(initial(), event('tool.started', 1, {functionName: 'export'}));
const tool = run => run.items.find(item => item.type === 'toolCall');

test('tool progress updates a running call before its result and survives completion', () => {
  let run = applyRunTimelineEvent(started(), event('tool.data', 2, {progress: {message: 'Exporting', completed: 3, total: 10}}));
  assert.equal(tool(run).status, 'running');
  assert.equal(toolProgressLabel(tool(run).progress, 'en'), 'Exporting · 3 / 10');
  run = applyRunTimelineEvent(run, event('tool.data', 3, {progress: {completed: 8, total: 10, data: {lastRecord: 'A'}}}));
  assert.equal(tool(run).progress.completed, 8);
  assert.equal(run.items.find(item => item.type === 'toolResult').value.lastRecord, 'A');
  run = applyRunTimelineEvent(run, event('tool.completed', 4, {result: {exported: 10}}));
  assert.equal(tool(run).status, 'success');
  const finished = tool(run).progress;
  run = applyRunTimelineEvent(run, event('tool.data', 5, {progress: {completed: 9, total: 10}}));
  assert.deepEqual(tool(run).progress, finished);
});

test('heartbeat and missing or invalid counters never invent progress', () => {
  let run = applyRunTimelineEvent(started(), event('tool.data', 2, {progress: {event: 'heartbeat', completed: 5, total: 10}}));
  assert.equal(tool(run).progress, undefined);
  run = applyRunTimelineEvent(run, event('tool.data', 3, {progress: {message: 'Waiting for provider', completed: -1, total: Infinity}}));
  assert.equal(toolProgressLabel(tool(run).progress, 'en'), 'Waiting for provider');
  assert.equal(tool(run).progress.completed, undefined);
  assert.equal(tool(run).progress.total, undefined);
});

test('stream adapter data contains explicit provider counters and replaces snapshot details', () => {
  let run = started();
  for (let seq = 2; seq < 6; seq++) run = applyRunTimelineEvent(run, event('tool.data', seq,
    {progress: {event: 'data', data: {message: 'Indexing', completed: seq, total: 8}}}));
  assert.equal(toolProgressLabel(tool(run).progress, 'en'), 'Indexing · 5 / 8');
  assert.equal(run.items.filter(item => item.type === 'toolResult').length, 1);
  assert.equal(run.items.find(item => item.type === 'toolResult').value.completed, 5);
});

test('no-progress pause reason is visible and has a localized next action', () => {
  const message = 'export is still producing the same outcome after a strategy change was requested.';
  let run = applyRunTimelineEvent(started(), event('agent.error', 2, {code: 'no_progress', message}));
  run = applyRunTimelineEvent(run, event('run.paused', 3));
  assert.equal(run.status, 'paused');
  assert.equal(run.pauseError, message);
  assert.match(businessErrorMessage(run.pauseError, 'zh'), /任务已暂停/);
  assert.match(businessErrorMessage(run.pauseError, 'en'), /Add information/);
});
