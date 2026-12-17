import assert from 'node:assert/strict';
import test from 'node:test';
import {
  applyRunTimelineEvent,
  createRunTimeline,
  groupRunTimelineItems,
  shouldShowThinkingPlaceholder,
  toggleRunTimeline,
} from '../src/runTimeline.ts';

function event(type, data = {}, sequence = 1, lifecycle = 'completed') {
  return {
    eventId: `event-${sequence}`,
    threadId: 'thread',
    runId: 'run',
    sequence,
    timestamp: `2026-10-25T02:00:${String(sequence).padStart(2, '0')}Z`,
    type,
    lifecycle,
    data,
  };
}

function newRun() {
  return createRunTimeline({
    id: 'execution',
    threadId: 'thread',
    promptMessageId: 'message',
    prompt: 'Search the latest AI news',
    startedAt: '2026-10-25T02:00:00Z',
  });
}

test('a new model request archives the previous reply before new streamed reasoning', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('agent.chunk', { text: 'Previous reply' }, 1, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { model: 'main' }, 2, 'started'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { reasoning: 'New ' }, 3, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { reasoning: 'reasoning' }, 4, 'delta'));
  assert.equal(run.answer, '');
  assert.deepEqual(run.items.map((item) => item.type), ['assistantMessage', 'modelRequest', 'reasoning']);
  assert.equal(run.items[0].content, 'Previous reply');
  assert.equal(run.items[2].content, 'New reasoning');
  run = applyRunTimelineEvent(run, event('agent.chunk', { text: 'Next reply' }, 5, 'delta'));
  assert.equal(run.answer, 'Next reply');
});

test('tool arguments are visible while generated and are not shown as executed calls', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('agent.chunk', { model: 'main' }, 1, 'started'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { reasoning: 'Read the file' }, 2, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { text: 'Reading now.' }, 3, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { toolCallDeltas: [{ index: 0, id: 'call-1', name: 'read', arguments: '{"path":' }] }, 4, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { toolCallDeltas: [{ index: 0, id: null, name: null, arguments: '"x"}' }] }, 5, 'delta'));
  assert.equal(run.answer, '');
  assert.deepEqual(run.items.map((item) => item.type), ['reasoning', 'assistantMessage', 'modelRequest']);
  const pending = run.items.at(-1);
  assert.equal(pending.status, 'running');
  assert.equal(pending.value.streamingToolCalls[0].name, 'read');
  assert.equal(pending.value.streamingToolCalls[0].arguments, '{"path":"x"}');
  assert.equal(run.items.some((item) => item.type === 'toolCall'), false);
  run = applyRunTimelineEvent(run, event('agent.chunk', { reasoning: 'Read the file', text: 'Reading now.' }, 6));
  assert.equal(run.items.filter((item) => item.type === 'reasoning').length, 1);
  assert.equal(run.answer, '');
  assert.equal(run.items.filter((item) => item.type === 'assistantMessage').length, 1);
  run = applyRunTimelineEvent(run, event('model.request_timing', { model: 'main', durationMs: 4000 }, 7));
  assert.equal(run.items.filter((item) => item.type === 'modelRequest').length, 1);
  assert.equal(run.items.at(-1).status, 'success');
});

test('streamed reply, completion and durable message render once across timing and tool events', () => {
  const content = '现在补充应用矩阵的响应式规则，并删除临时文件：';
  const events = [
    event('agent.chunk', { model: 'main' }, 1, 'started'),
    event('agent.chunk', { text: content }, 2, 'delta'),
    event('agent.chunk', { toolCallDeltas: [{ index: 0, name: 'edit', arguments: '{}' }] }, 3, 'delta'),
    event('agent.chunk', { text: content }, 4),
    event('model.request_timing', { model: 'main', durationMs: 4000 }, 5),
    event('agent.message', { content }, 6),
    event('agent.function_call', { functionCall: { id: 'call', name: 'edit', arguments: {} } }, 7),
  ];
  const visibleReplies = (run) => [...run.items.filter((item) => item.type === 'assistantMessage').map((item) => item.content), ...(run.answer ? [run.answer] : [])];
  let run = newRun();
  for (const entry of events) {
    run = applyRunTimelineEvent(run, entry);
    if (entry.sequence >= 2) assert.deepEqual(visibleReplies(run), [content]);
  }
  const replayed = events.reduce(applyRunTimelineEvent, newRun());
  assert.deepEqual(visibleReplies(replayed), [content]);
  // A subsequent model request may legitimately say the same words again.
  run = applyRunTimelineEvent(run, event('agent.chunk', { model: 'main' }, 8, 'started'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { text: content }, 9, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { text: content }, 10));
  run = applyRunTimelineEvent(run, event('agent.message', { content }, 11));
  assert.deepEqual(visibleReplies(run), [content, content]);
});

test('durable reply reconciles authoritative content into its archived streamed message', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('agent.chunk', {}, 1, 'started'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { text: 'Partial' }, 2, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { toolCallDeltas: [{ index: 0, arguments: '{}' }] }, 3, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { text: 'Partial reply completed.' }, 4));
  run = applyRunTimelineEvent(run, event('model.request_timing', {}, 5));
  run = applyRunTimelineEvent(run, event('agent.message', { content: 'Partial reply completed.' }, 6));
  assert.equal(run.answer, '');
  assert.deepEqual(run.items.filter((item) => item.type === 'assistantMessage').map((item) => item.content), ['Partial reply completed.']);
});

test('active run starts expanded and keeps streamed text provisional', () => {
  let run = newRun();
  assert.equal(run.collapsed, false);
  assert.equal(run.finalAnswerReady, false);

  run = applyRunTimelineEvent(run, event('agent.chunk', { text: '我先搜索一下。', kind: 'text' }, 1, 'delta'));
  const rows = groupRunTimelineItems(run.items);
  assert.equal(run.answer, '我先搜索一下。');
  assert.equal(rows.length, 0);
});

test('thinking placeholder disappears as soon as visible assistant output arrives', () => {
  let run = { ...newRun(), status: 'running' };
  assert.equal(shouldShowThinkingPlaceholder(run), true);

  run = applyRunTimelineEvent(run, event('agent.chunk', { text: 'Here is the answer.', kind: 'text' }, 1, 'delta'));
  assert.equal(shouldShowThinkingPlaceholder(run), false);
});

test('visible assistant output closes the active processing indicator', () => {
  let run = { ...newRun(), status: 'running' };
  run = applyRunTimelineEvent(run, event('agent.chunk', { kind: 'reasoning' }, 1, 'delta'));
  assert.equal(run.items.some((item) => item.type === 'reasoning' && item.status === 'running'), true);

  run = applyRunTimelineEvent(run, event('agent.chunk', { text: 'Answer', kind: 'text' }, 2, 'delta'));
  assert.equal(run.items.some((item) => item.type === 'reasoning' && item.status === 'running'), false);
  assert.equal(run.status, 'running');
});

test('tool-call response and each operation remain visible in the event order', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('agent.message', { content: '我先搜索一下。' }, 1));
  assert.equal(run.finalAnswerReady, false);
  assert.equal(run.answer, '我先搜索一下。');

  run = applyRunTimelineEvent(run, event('agent.function_call', {
    functionCall: { id: 'call-1', name: 'websearch', arguments: { query: 'latest AI news' } },
  }, 2));
  run = applyRunTimelineEvent(run, event('tool.completed', {
    callId: 'call-1', functionName: 'websearch', result: { count: 3 },
  }, 3));
  run = applyRunTimelineEvent(run, event('model.request_timing', { model: 'main-model', durationMs: 1200 }, 4));

  const rows = groupRunTimelineItems(run.items);
  // Activity rows may be grouped visually, but every operation must remain in order.
  const visibleItems = rows.flatMap((row) => row.kind === 'activityGroup' ? row.items : [row.item]);
  assert.deepEqual(visibleItems.map((item) => item.type), ['assistantMessage', 'toolCall', 'modelRequest']);
  assert.equal(visibleItems[0].content, '我先搜索一下。');
  assert.equal(visibleItems[1].collapsed, true);
  assert.equal(run.items.some((item) => item.type === 'toolResult' && item.parentId === 'tool-call-1'), true);
});

test('reasoning streams into readable segments around tool calls and remains after run collapse', () => {
  let run = { ...newRun(), status: 'running' };
  run = applyRunTimelineEvent(run, event('agent.chunk', { reasoning: '先检查 ' }, 1, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.chunk', { reasoning: '项目结构。' }, 2, 'delta'));
  run = applyRunTimelineEvent(run, event('agent.function_call', {
    functionCall: { id: 'call-3', name: 'list_files', arguments: { path: '.' } },
  }, 3));
  run = applyRunTimelineEvent(run, event('tool.completed', {
    callId: 'call-3', functionName: 'list_files', result: ['README.md'],
  }, 4));
  run = applyRunTimelineEvent(run, event('agent.chunk', { kind: 'thought', text: '接下来读取说明。' }, 5, 'delta'));
  run = applyRunTimelineEvent(run, event('run.completed', { output: '完成。' }, 6));

  const reasoning = run.items.filter((item) => item.type === 'reasoning');
  assert.deepEqual(reasoning.map((item) => item.content), ['先检查 项目结构。', '接下来读取说明。']);
  assert.deepEqual(reasoning.map((item) => item.collapsed), [false, false]);
  assert.equal(run.collapsed, true);

  run = toggleRunTimeline(run);
  assert.equal(run.collapsed, false);
  const rows = groupRunTimelineItems(run.items);
  assert.deepEqual(rows.map((row) => row.item.type), ['reasoning', 'toolCall', 'reasoning']);
  assert.equal(rows[0].item.content, '先检查 项目结构。');
  assert.equal(rows[2].item.content, '接下来读取说明。');
});

test('agent completion promotes the candidate to a final answer and collapses the process by default', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('agent.message', { content: '以下是搜索结果。' }, 1));
  assert.equal(run.finalAnswerReady, false);
  assert.equal(run.collapsed, false);

  run = applyRunTimelineEvent(run, event('agent.done', { finishReason: 'stop' }, 2));
  assert.equal(run.finalAnswerReady, true);
  assert.equal(run.answer, '以下是搜索结果。');
  assert.equal(run.collapsed, true);
});

test('a completed answer collapses even a manually expanded timeline, then respects reopening', () => {
  let run = toggleRunTimeline(newRun());
  run = toggleRunTimeline(run);
  assert.equal(run.collapsed, false);
  assert.equal(run.manuallyControlled, true);
  run = applyRunTimelineEvent(run, event('agent.done', { output: '完成。' }, 1));
  assert.equal(run.finalAnswerReady, true);
  assert.equal(run.collapsed, true);

  run = toggleRunTimeline(run);
  run = applyRunTimelineEvent(run, event('run.completed', { output: '完成。' }, 2));
  assert.equal(run.collapsed, false);
});

test('run completion without agent.done also collapses a previously expanded timeline', () => {
  let run = toggleRunTimeline(newRun());
  run = toggleRunTimeline(run);
  assert.equal(run.collapsed, false);
  run = applyRunTimelineEvent(run, event('run.completed', { output: '完成。' }, 1));
  assert.equal(run.finalAnswerReady, true);
  assert.equal(run.collapsed, true);
});

test('model requests, messages, and failed tool calls stay in timeline order', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('model.request_timing', { model: 'main', durationMs: 500 }, 1));
  run = applyRunTimelineEvent(run, event('agent.message', { content: '准备读取页面。' }, 2));
  run = applyRunTimelineEvent(run, event('agent.function_call', {
    functionCall: { id: 'call-2', name: 'websearch', arguments: { query: 'latest AI news' } },
  }, 3));
  run = applyRunTimelineEvent(run, event('tool.failed', {
    callId: 'call-2', functionName: 'websearch', message: 'timeout',
  }, 4));

  const rows = groupRunTimelineItems(run.items);
  assert.deepEqual(rows.map((row) => row.kind), ['standalone', 'progressMessage', 'standalone']);
  assert.equal(rows[2].item.type, 'toolCall');
  assert.equal(rows[2].item.status, 'error');
});

test('recovery pause exposes its reason even with collapsed activity', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('agent.error', {code: 'model_receipt_reconciliation_required', message: 'Receipt requires reconciliation'}));
  run = applyRunTimelineEvent(run, event('run.paused', {autoResumePending: false}, 2));
  assert.equal(run.status, 'paused');
  assert.equal(run.pauseError, 'Receipt requires reconciliation');
  run = applyRunTimelineEvent(run, event('run.resumed', {}, 3));
  assert.equal(run.pauseError, undefined);
});


test('skill selection joins adjacent activity and preserves each routing snapshot', () => {
  let run = newRun();
  run = applyRunTimelineEvent(run, event('skill.activated', {
    records: [{skillId: 'review', version: '1'}], routing: {mode: 'semantic', reason: 'Review requested'},
  }, 1));
  const first = run.items[0];
  run = applyRunTimelineEvent(run, event('agent.chunk', {kind: 'model.request'}, 2, 'started'));
  let rows = groupRunTimelineItems(run.items);
  assert.equal(rows[0].kind, 'activityGroup');
  assert.equal(rows[0].items[0].type, 'skillSelection');
  assert.equal(rows[0].items.length, 2);
  const activation = event('skill.activated', {records: [], routing: {mode: 'semantic', reason: 'Task changed'}}, 3);
  run = applyRunTimelineEvent(run, activation);
  run = applyRunTimelineEvent(run, activation);
  assert.equal(run.items.filter(item => item.type === 'skillSelection').length, 2);
  assert.deepEqual(first.value.activeSkills, [{skillId: 'review', version: '1'}]);
  assert.deepEqual(run.items.at(-1).value.activeSkills, []);
});
