import assert from 'node:assert/strict';
import test from 'node:test';
import { consumeHarnessEventStream, replayRunHistory, followRunEvents, followTraceEvents, traceStatusForEvent, waitForHarnessRunOutcome, observeRunCompletion, recoverRunTransportFailure } from '../src/event_stream.ts';

test('event log follows every historical pause and reflects the current run', async () => {
  const types = ['run.started', 'run.paused', 'run.resumed', 'run.paused', 'run.resumed', 'run.verification', 'run.completed'];
  const cursors = [];
  const seen = [];
  const statuses = [];
  let status = 'idle';
  await followTraceEvents(async (cursor, emit) => {
    cursors.push(cursor);
    for (let i = cursor; i < types.length; i++) {
      const event = { sequence: i + 1, type: types[i] };
      const keep = emit(event);
      if (!keep || event.type === 'run.paused') return;
    }
  }, (event) => {
    seen.push(event.sequence);
    status = traceStatusForEvent(status, event);
    statuses.push(status);
  }, new AbortController().signal);
  assert.deepEqual(cursors, [0, 2, 4]);
  assert.deepEqual(seen, [1, 2, 3, 4, 5, 6, 7]);
  assert.deepEqual(statuses, ['running', 'paused', 'running', 'paused', 'running', 'running', 'completed']);
});

test('live resume follows old pause boundaries to new reasoning and the current pause', async () => {
  const types = ['run.paused', 'run.resumed', 'agent.chunk', 'run.paused', 'run.resumed', 'agent.chunk', 'run.paused'];
  const cursors = [];
  const seen = [];
  await followRunEvents(async (cursor, emit) => {
    cursors.push(cursor);
    for (let i = cursor; i < types.length; i++) {
      const keep = emit({ sequence: i + 1, type: types[i] });
      // The server closes even if the observer ignores this old pause.
      if (!keep || types[i] === 'run.paused') return;
    }
  }, 0, (event) => {
    seen.push(event.sequence);
    return event.sequence !== 7;
  }, new AbortController().signal, 0);
  assert.deepEqual(cursors, [0, 1, 4]);
  assert.deepEqual(seen, [1, 2, 3, 4, 5, 6, 7]);
});

test('live stream reconnects without duplicate deltas and aborts an empty response loop', async () => {
  const controller = new AbortController();
  const cursors = [];
  const seen = [];
  await followRunEvents(async (cursor, emit) => {
    cursors.push(cursor);
    if (cursors.length === 1) {
      emit({ sequence: 10, type: 'agent.chunk' });
      throw new TypeError('Load failed');
    }
    if (cursors.length === 2) {
      emit({ sequence: 10, type: 'agent.chunk' });
      emit({ sequence: 11, type: 'agent.chunk' });
      return;
    }
    controller.abort();
  }, 9, (event) => { seen.push(event.sequence); }, controller.signal, 0);
  assert.deepEqual(cursors, [9, 10, 11]);
  assert.deepEqual(seen, [10, 11]);
});

test('live stream surfaces observer failures instead of silently dropping progress', async () => {
  await assert.rejects(followRunEvents(async (_, emit) => {
    emit({ sequence: 1, type: 'agent.chunk' });
  }, 0, () => { throw new Error('timeline update failed'); }, new AbortController().signal), /timeline update failed/);
});

test('result fallback keeps querying running snapshots until the run finishes', async () => {
  const controller = new AbortController();
  let reads = 0;
  const result = await waitForHarnessRunOutcome(async () => {
    reads++;
    return { status: reads === 1 ? 'running' : 'completed', output: 'done' };
  }, controller.signal, 0, 0);
  assert.equal(reads, 2);
  assert.equal(result.status, 'completed');
});

test('result fallback survives a transient read error and stops on abort', async () => {
  const controller = new AbortController();
  let reads = 0;
  const outcome = waitForHarnessRunOutcome(async () => {
    reads++;
    if (reads === 1) throw new Error('temporary connection failure');
    controller.abort();
    return { status: 'running' };
  }, controller.signal, 0, 0);
  await assert.rejects(outcome, { name: 'AbortError' });
  assert.equal(reads, 2);
});

function eventFrame(type) {
  return `event: ${type}\ndata: ${JSON.stringify({
    eventId: `event-${type}`,
    threadId: 'thread-1',
    runId: 'run-1',
    sequence: 1,
    timestamp: '2026-10-26T00:00:00.000Z',
    type,
    lifecycle: 'completed',
    data: {},
  })}\n\n`;
}

test('terminal event cancellation does not block stream completion', async () => {
  const frame = new TextEncoder().encode(eventFrame('run.completed'));
  const body = new ReadableStream({
    start(controller) {
      controller.enqueue(frame);
    },
    cancel() {
      // Simulate a WebView transport that waits for the server to close SSE.
      return new Promise(() => {});
    },
  });
  const received = [];

  await Promise.race([
    consumeHarnessEventStream(body, (event) => {
      received.push(event.type);
      return false;
    }),
    new Promise((_, reject) => {
      setTimeout(() => reject(new Error('terminal SSE cancellation blocked')), 250);
    }),
  ]);

  assert.deepEqual(received, ['run.completed']);
});

test('event observer errors propagate instead of being swallowed as bad JSON', async () => {
  const body = new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(eventFrame('run.completed')));
      controller.close();
    },
  });

  await assert.rejects(
    consumeHarnessEventStream(body, () => {
      throw new Error('timeline update failed');
    }),
    /timeline update failed/,
  );
});


test('an SSE transport failure settles from the confirmed paused snapshot', async () => {
  const controller = new AbortController();
  let reads = 0;
  const result = waitForHarnessRunOutcome(async () => {
    if (++reads === 1) throw new TypeError('Load failed');
    return { status: 'paused' };
  }, controller.signal, 0, 0);
  const outcome = await observeRunCompletion(Promise.reject(new TypeError('Load failed')), result, () => false, controller.signal);
  assert.equal(outcome.status, 'paused');
});

test('a continuation pause is not treated as a manual pause', async () => {
  const controller = new AbortController();
  let reads = 0;
  const result = await waitForHarnessRunOutcome(async () => ++reads === 1
    ? { status:'paused', summary:{autoResumePending:true} }
    : { status:'completed' }, controller.signal, 0, 0);
  assert.equal(result.status, 'completed');
});

test('observation bugs are still surfaced rather than treated as disconnection', async () => {
  const controller = new AbortController();
  await assert.rejects(observeRunCompletion(Promise.reject(new Error('timeline update failed')),
    new Promise(() => {}), () => false, controller.signal), /timeline update failed/);
});


test('an authoritative paused snapshot repairs a cached client transport failure', () => {
  const run = { status:'failed', finalAnswerReady:false, finishedAt:'now',
    items:[{type:'error',content:'Load failed'},{type:'reasoning',content:'working'}] };
  const recovered = recoverRunTransportFailure(run, 'paused');
  assert.equal(recovered.status, 'paused');
  assert.equal(recovered.finishedAt, undefined);
  assert.equal(recovered.items.length, 1);
  assert.equal(recoverRunTransportFailure({...run, summary:{status:'failed'}}, 'paused').status, 'failed');
  assert.equal(recoverRunTransportFailure(run, 'failed').status, 'failed');
});


test('historical replay reconnects after each pause and reaches the actual failure', async () => {
  const types = ['run.paused', 'run.resumed', 'turn.steered', 'run.paused', 'run.resumed', 'run.failed'];
  const cursors = [];
  const seen = [];
  await replayRunHistory(async (cursor, emit) => {
    cursors.push(cursor);
    for (let i = cursor; i < types.length; i++) {
      if (!emit({sequence: i + 1, type: types[i]})) break;
    }
  }, (event) => seen.push(event.type), new AbortController().signal);
  assert.deepEqual(cursors, [0, 1, 4]);
  assert.deepEqual(seen, types);
});
