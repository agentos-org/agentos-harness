import assert from 'node:assert/strict';
import test from 'node:test';
import { businessErrorMessage } from '../src/errorPresentation.ts';
import { createRunTimeline, applyRunTimelineEvent } from '../src/runTimeline.ts';

test('business prompts handle structured codes and legacy exception messages', () => {
  const legacy = 'RequestFailedException(message: 余额不足, statusCode: 200)';
  assert.equal(businessErrorMessage(legacy, 'zh'), '模型账户余额不足，请充值或切换模型后继续。');
  assert.match(businessErrorMessage('', 'en', 'model_provider_billingRequired'), /insufficient balance/);
  for (const code of ['quotaExhausted', 'authenticationFailed', 'rateLimited', 'modelUnavailable', 'contextRejected', 'transient']) {
    assert.ok(businessErrorMessage('', 'zh', `model_provider_${code}`));
    assert.ok(businessErrorMessage('', 'en', `model_provider_${code}`));
  }
  assert.equal(businessErrorMessage('Unexpected disk failure', 'en'), undefined);
});

test('propagated stream errors appear once and a later request failure remains visible', () => {
  let run = createRunTimeline({id: 'r', threadId: 't', promptMessageId: 'p', prompt: 'Hi'});
  const event = (sequence, type, data) => ({
    eventId: `e${sequence}`, sequence, threadId: 't', runId: 'r',
    timestamp: '2026-11-06T07:00:00Z', lifecycle: 'failed', type, data,
  });
  const error = 'RequestFailedException(message: 余额不足, statusCode: 200)';
  for (const sequence of [1, 3]) {
    run = applyRunTimelineEvent(run, event(sequence, 'agent.chunk', {error}));
    run = applyRunTimelineEvent(run, event(sequence + 1, 'agent.error', {
      code: 'model_provider_billingRequired', message: error,
    }));
  }
  const errors = run.items.filter(item => item.type === 'error');
  assert.equal(errors.length, 2);
  assert.match(errors[0].content, /model_provider_billingRequired/);
});

test('automatic recovery clears unfinished output and annotates the request without a user error', () => {
  let run = createRunTimeline({id: 'r', threadId: 't', promptMessageId: 'p', prompt: 'Write'});
  function apply(sequence, type, lifecycle, data) {
    run = applyRunTimelineEvent(run, {eventId: String(sequence), sequence, threadId: 't', runId: 'r',
      timestamp: '2026-11-06T07:00:00Z', type, lifecycle, data});
  }
  apply(1, 'agent.chunk', 'started', {});
  apply(2, 'agent.chunk', 'delta', {text: 'unfinished'});
  apply(3, 'model.request_timing', 'completed', {finishReason: 'length'});
  apply(4, 'agent.chunk', 'info', {kind: 'output_limit_recovery', stage: 1});
  assert.equal(run.status, 'running');
  assert.equal(run.answer, '');
  assert.deepEqual(run.items.map(i => i.type), ['modelRequest']);
  assert.equal(run.items[0].value.outputRecovery, 1);
  assert.match(businessErrorMessage('The model made no progress after automatic output recovery.', 'zh', 'model_output_limit'), /自动拆步后仍无进展/);
  assert.match(businessErrorMessage('', 'zh', 'run_token_budget_exceeded'), /总预算/);
  assert.match(businessErrorMessage('Tool arguments were still incomplete after automatic output recovery.', 'zh', 'model_output_limit'), /这次调用没有执行/);
});
