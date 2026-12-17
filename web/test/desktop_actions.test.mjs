import assert from 'node:assert/strict';
import test from 'node:test';
import { desktopActionFromEvent } from '../src/desktopActions.ts';
import { applyRunTimelineEvent, createRunTimeline } from '../src/runTimeline.ts';

function actionEvent(overrides = {}) {
  return {
    eventId: 'event-a', runId: 'run-a', callId: 'call-a', sequence: 1,
    type: 'tool.completed', lifecycle: 'completed', timestamp: '2026-01-01T00:00:00Z',
    data: {
      toolId: 'harness.desktop.panels', functionName: 'harness_draft_terminal_command',
      result: { desktopPanel: 'terminal', command: 'pwd', status: 'requested' },
    },
    ...overrides,
  };
}

test('desktop actions require the host tool identity and completed result', () => {
  const event = actionEvent();
  assert.equal(desktopActionFromEvent(event).command, 'pwd');
  assert.equal(desktopActionFromEvent({ ...event, type: 'tool.started' }), undefined);
  assert.equal(desktopActionFromEvent({ ...event, data: { ...event.data, toolId: 'other' } }), undefined);
  assert.equal(desktopActionFromEvent({ ...event, data: { ...event.data, result: '{invalid' } }), undefined);
});

test('the same call is recorded once across live and restored result shapes', () => {
  const event = actionEvent();
  const run = createRunTimeline({ id: 'run-a', threadId: 'thread', promptMessageId: 'prompt', prompt: 'Show terminal', startedAt: event.timestamp });
  const streamed = applyRunTimelineEvent(run, actionEvent({ type: 'tool.data' }));
  const completed = applyRunTimelineEvent(streamed, actionEvent({ sequence: 2, data: { ...event.data, result: JSON.stringify(event.data.result) } }));
  assert.deepEqual(completed.desktopActions, [{ id: 'run-a:call-a', timestamp: event.timestamp, kind: 'terminal', command: 'pwd', directory: undefined }]);
});
