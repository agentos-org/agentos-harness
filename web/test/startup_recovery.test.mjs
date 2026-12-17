import assert from 'node:assert/strict';
import test from 'node:test';
import { retryUntilSuccess } from '../src/startupRecovery.ts';

test('an unavailable runtime retries history and workspaces independently', async () => {
  let online = false;
  let threadCalls = 0;
  let workspaceCalls = 0;
  const loadThreads = retryUntilSuccess(async () => {
    threadCalls++;
    if (!online) throw new Error('runtime offline');
  });
  const loadWorkspaces = retryUntilSuccess(async () => { workspaceCalls++; });

  await Promise.all([loadThreads(), loadWorkspaces()]);
  online = true;
  await Promise.all([loadThreads(), loadWorkspaces()]);
  await Promise.all([loadThreads(), loadWorkspaces()]);

  assert.equal(threadCalls, 2);
  assert.equal(workspaceCalls, 1);
});

test('health checks cannot overlap an in-flight history request', async () => {
  let finish;
  let calls = 0;
  const load = retryUntilSuccess(async () => {
    calls++;
    await new Promise((resolve) => { finish = resolve; });
  });
  const first = load();
  await load();
  assert.equal(calls, 1);
  finish();
  await first;
  await load();
  assert.equal(calls, 1);
});
