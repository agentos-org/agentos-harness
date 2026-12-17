import assert from 'node:assert/strict';
import test from 'node:test';
import { withoutSupersededTurnMessages } from '../src/threadReconciliation.ts';

test('removes cached errors for edited turns without hiding genuine failures', () => {
  const messages = [
    { id: 'old-prompt', role: 'user', turnId: 'edited', runId: 'old' },
    { id: 'old-error', role: 'assistant', outcome: { status: 'failed', runId: 'old' } },
    { id: 'other-error', role: 'assistant', turnId: 'kept', outcome: { status: 'failed', runId: 'other' } },
    { id: 'answer', role: 'assistant', turnId: 'new', runId: 'new' },
    { id: 'draft', role: 'user', content: 'unsent' },
  ];
  const snapshot = {
    supersededTurnIds: ['edited'],
    runSummaries: [
      { runId: 'old', turnId: 'edited', status: 'failed' },
      { runId: 'other', turnId: 'kept', status: 'failed' },
      { runId: 'new', turnId: 'new', status: 'completed' },
    ],
  };
  assert.deepEqual(withoutSupersededTurnMessages(messages, snapshot).map(m => m.id),
    ['other-error', 'answer', 'draft']);
  assert.equal(withoutSupersededTurnMessages(messages, {}), messages);
});
