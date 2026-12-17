import assert from 'node:assert/strict';
import test from 'node:test';
import { buildSteerDecisionRequest, canDecideSteering, decideSteering, sameSteeringTarget } from '../src/steerDecision.ts';

const eligible = {
  engine: 'agentos', permission: 'trust', status: 'running', runId: 'run',
  threadId: 'thread', modelAvailable: true, hasImages: false, editing: false, blocked: false,
};
const context = {
  newMessage: '只看最近十条', modelId: 'decision-model', contextWindowSize: 4096,
  queuedDrafts: [{content: '整理下载目录'}],
  messages: [{role: 'user', content: 'PRIVATE_HISTORY'}],
  run: {threadId: 'thread', runId: 'run', status: 'running', prompt: '查看最近的群聊',
    items: [{type: 'reasoning', content: 'PRIVATE_REASONING'}]},
};

test('only a running AgentOS Trust task is eligible, including at dispatch time', () => {
  assert.equal(canDecideSteering(eligible), true);
  for (const update of [{engine:'codex'}, {engine:'deepseek'}, {permission:'review'}, {status:'paused'}, {hasImages:true}, {blocked:true}]) {
    assert.equal(canDecideSteering({...eligible, ...update}), false);
    assert.equal(sameSteeringTarget(eligible, {...eligible, ...update}), false);
  }
  assert.equal(sameSteeringTarget(eligible, {...eligible, runId:'other'}), false);
});

test('request carries target and instruction; model policy and history come from the server', () => {
  assert.deepEqual(buildSteerDecisionRequest(context), {threadId: 'thread', runId: 'run', newMessage: '只看最近十条'});
  assert.equal(buildSteerDecisionRequest({...context, newMessage: ' '}), null);
  assert.equal(buildSteerDecisionRequest({...context, run: {...context.run, threadId: undefined}}), null);
});

test('Harness advice is used without duplicating server thresholds and malformed responses queue', async (t) => {
  let sent;
  const fetch = t.mock.method(globalThis, 'fetch');
  for (const [body, expected] of [
    [{decision:'steer', reason:'explicit_current_task_change', confidence:0.95}, 'steer'],
    [{decision:'queue', reason:'uncertain', confidence:0.4}, 'queue'],
    [{decision:'queue', reason:'independent_task', confidence:1}, 'queue'],
    [{decision:'unknown', reason:'bad'}, 'queue'],
    [{answers:{dispatch:{type:'choice',choice:'steer',confidence:1}}}, 'queue'],
  ]) {
    fetch.mock.mockImplementation(async (url, options) => { sent = {url, ...options}; return Response.json(body); });
    assert.equal((await decideSteering(context, {harnessUrl:'/v1/threads/thread/decisions/steering'})).decision, expected);
    assert.equal(sent.url, '/v1/threads/thread/decisions/steering');
    assert.doesNotMatch(sent.body, /PRIVATE_|model|questions/);
  }
  fetch.mock.mockImplementation(async (_url, {signal}) => new Promise((_, reject) => {
    signal.addEventListener('abort', () => reject(signal.reason), {once:true});
  }));
  assert.equal((await decideSteering(context, {harnessUrl:'/decision', timeoutMs:5})).reason, 'decision_cancelled_or_timed_out');
});

test('native diagnostic logs correlate Harness response without copying auth tokens or server context', async (t) => {
  const entries = [];
  const previousWindow = Object.getOwnPropertyDescriptor(globalThis, 'window');
  t.after(() => {
    if (previousWindow) Object.defineProperty(globalThis, 'window', previousWindow);
    else delete globalThis.window;
  });
  globalThis.window = {__TAURI_INTERNALS__: {invoke: async (command, args) => {
    assert.equal(command, 'log_steering_decision'); entries.push(JSON.parse(args.entry));
  }}};
  const raw = JSON.stringify({decision:'queue', reason:'independent_task', confidence:0.91, modelId:'server-model', durationMs:10});
  let sent;
  t.mock.method(globalThis, 'fetch', async (_url, options) => { sent = options.body; return new Response(raw); });
  const outcome = await decideSteering(context, {harnessUrl: '/decision', token: 'TEST_SECRET'});
  assert.equal(entries[0].requestBody, sent);
  assert.equal(entries[1].responseBody, raw);
  assert.equal(entries[2].reason, 'independent_task');
  assert.equal(outcome.modelId, 'server-model');
  assert.equal(outcome.durationMs, 10);
  assert.equal(new Set(entries.map(entry => entry.traceId)).size, 1);
  assert.doesNotMatch(JSON.stringify(entries), /TEST_SECRET|PRIVATE_HISTORY|PRIVATE_REASONING/);
});
