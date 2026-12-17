import assert from 'node:assert/strict';
import test from 'node:test';
import { prepareEditedResend } from '../src/editedResend.ts';

test('editing a failed instruction clears identities and summaries that would restore the failure', () => {
  const earlier = { id: 'earlier', role: 'user', content: 'earlier', turnId: 'turn-1', runId: 'run-1' };
  const images = [{ id: 'image' }];
  const thread = {
    id: 'thread', revision: 2, activeRunId: 'run-2', hasPausedRun: true,
    messages: [earlier,
      { id: 'edited', role: 'user', content: 'same text', turnId: 'turn-2', runId: 'run-2', images },
      { id: 'failure', role: 'assistant', content: 'failed', turnId: 'turn-2', outcome: { status: 'failed', runId: 'run-2' } },
    ],
    runSummaries: [
      { runId: 'run-1', turnId: 'turn-1', status: 'completed' },
      { runId: 'run-2', turnId: 'turn-2', status: 'failed' },
    ],
  };
  // Resending unchanged text must also replace the failed attempt.
  const next = prepareEditedResend(thread, 'edited', 'same text', 'now', 3);
  assert.equal(next.revision, 3);
  assert.equal(next.activeRunId, null);
  assert.equal(next.hasPausedRun, false);
  assert.deepEqual(next.runSummaries, [thread.runSummaries[0]]);
  assert.equal(next.messages.length, 2);
  assert.equal(next.messages[0], earlier);
  assert.equal(next.messages[1].turnId, undefined);
  assert.equal(next.messages[1].runId, undefined);
  assert.equal(next.messages[1].outcome, undefined);
  assert.equal(next.messages[1].images, images);
  assert.equal(thread.messages.length, 3);
  assert.equal(thread.messages[1].turnId, 'turn-2');
});

test('missing edit target leaves the thread unchanged', () => {
  const thread = { messages: [] };
  assert.equal(prepareEditedResend(thread, 'missing', 'text', 'now'), thread);
});
