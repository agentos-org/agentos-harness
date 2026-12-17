import type { RunTimeline } from './runTimeline';
import type { HarnessEvent, RunStatus } from './types';

/** Resume live observation after a historical pause or a dropped connection. */
export async function followRunEvents(
  readSegment: (afterSequence: number, onEvent: (event: HarnessEvent) => boolean) => Promise<void>,
  afterSequence: number,
  onEvent: (event: HarnessEvent) => boolean | void,
  signal: AbortSignal,
  retryDelayMs = 500,
): Promise<void> {
  let cursor = afterSequence;
  let stopped = false;
  while (!signal.aborted && !stopped) {
    const previousCursor = cursor;
    try {
      await readSegment(cursor, (event) => {
        if (signal.aborted || stopped) return false;
        if (event.sequence <= cursor) return true;
        // Only advance after the observer successfully applies the event.
        stopped = onEvent(event) === false;
        cursor = event.sequence;
        return !stopped;
      });
    } catch (error) {
      if (signal.aborted) return;
      if (!isRunTransportError(error)) throw error;
    }
    if (signal.aborted || stopped) return;
    // Replay boundaries with progress can be followed immediately. Empty
    // responses and transport failures back off instead of spinning.
    if (cursor === previousCursor) {
      await new Promise<void>((resolve) => {
        const finish = () => {
          clearTimeout(timer);
          signal.removeEventListener('abort', finish);
          resolve();
        };
        const timer = setTimeout(finish, retryDelayMs);
        signal.addEventListener('abort', finish, { once: true });
        if (signal.aborted) finish();
      });
    }
  }
}

/** The event log must cross historical pause boundaries and follow the live run. */
export function followTraceEvents(
  readSegment: (afterSequence: number, onEvent: (event: HarnessEvent) => boolean) => Promise<void>,
  onEvent: (event: HarnessEvent) => void,
  signal: AbortSignal,
): Promise<void> {
  return followRunEvents(readSegment, 0, (event) => {
    onEvent(event);
    return !['run.completed', 'run.failed', 'run.cancelled', 'turn.cancelled'].includes(event.type);
  }, signal);
}

export function traceStatusForEvent(current: RunStatus, event: HarnessEvent): RunStatus {
  if (event.type === 'command.queued') return 'queued';
  if (['run.started', 'run.resumed', 'turn.started', 'turn.resumed'].includes(event.type)) return 'running';
  if (['run.paused', 'turn.paused'].includes(event.type)) return 'paused';
  if (event.type === 'run.completed') return 'completed';
  if (event.type === 'run.failed') return 'failed';
  if (['run.cancelled', 'turn.cancelled'].includes(event.type)) return 'cancelled';
  return current;
}

/** The run-scoped endpoint closes at each pause, including historical ones. */
export async function replayRunHistory(
  readSegment: (afterSequence: number, onEvent: (event: HarnessEvent) => boolean) => Promise<void>,
  onEvent: (event: HarnessEvent) => void,
  signal: AbortSignal,
  pausedAt?: string,
): Promise<void> {
  let cursor = 0;
  while (!signal.aborted) {
    let boundary: HarnessEvent | undefined;
    await readSegment(cursor, (event) => {
      if (signal.aborted) return false;
      if (event.sequence <= cursor) return true;
      cursor = event.sequence;
      onEvent(event);
      if (!['run.paused', 'run.completed', 'run.failed', 'run.cancelled'].includes(event.type)) return true;
      boundary = event;
      return false;
    });
    if (signal.aborted) return;
    if (!boundary) throw new Error('Run history ended before a lifecycle boundary');
    if (boundary.type !== 'run.paused' ||
        (pausedAt && Date.parse(boundary.timestamp) >= Date.parse(pausedAt))) return;
  }
}

/** A slow command receipt must not hide an already confirmed control outcome. */
export async function confirmRunControl<T extends {status: string; summary?: {lastActivityAt?: string | null}}>(
  send: () => Promise<{status: string; reason?: string | null}>,
  read: () => Promise<T>,
  expected: string,
  signal: AbortSignal,
  intervalMs = 250,
): Promise<T> {
  const before = expected === 'running' ? await read() : undefined;
  let rejection: unknown;
  // Always observe the receipt, including errors arriving after confirmation.
  const delivery = send().then((receipt) => {
    if (receipt.status === 'rejected') rejection = new Error(receipt.reason || 'Run control rejected');
  }, (error) => { if (!isRunTransportError(error) && !signal.aborted) rejection = error; });
  while (!signal.aborted) {
    if (rejection) throw rejection;
    try {
      const result = await read();
      if (signal.aborted) break;
      if (result.status === expected ||
          (expected === 'running' && ['waitingForApproval', 'waitingForHumanInput', 'waitingForTool', 'waitingForAdmission'].includes(result.status)) ||
          (expected === 'running' && result.status === 'paused' &&
            Boolean(result.summary?.lastActivityAt) && result.summary?.lastActivityAt !== before?.summary?.lastActivityAt) ||
          ['completed', 'failed', 'cancelled'].includes(result.status)) {
        // Keep controls pending until the command ledger acknowledges delivery;
        // a subsequent resume must use the revision produced by this command.
        await delivery;
        if (signal.aborted) break;
        if (rejection) throw rejection;
        return result;
      }
    } catch (error) {
      if (!isRunTransportError(error) && !signal.aborted) throw error;
    }
    await new Promise<void>((resolve) => {
      const finish = () => { clearTimeout(timer); signal.removeEventListener('abort', finish); resolve(); };
      const timer = setTimeout(finish, intervalMs);
      signal.addEventListener('abort', finish, {once:true});
      if (signal.aborted) finish();
    });
  }
  throw signal.reason || new DOMException('Run control confirmation aborted', 'AbortError');
}

/** Result snapshots also settle a Run when its terminal SSE frame is missing. */
export async function waitForHarnessRunOutcome<T extends { status: string; summary?: { autoResumePending?: boolean } }>(
  readResult: () => Promise<T>,
  signal: AbortSignal,
  pollIntervalMs = 1500,
  settlementGraceMs = 250,
): Promise<T> {
  const aborted = () => signal.reason || new DOMException('Run observation aborted', 'AbortError');
  const wait = (durationMs: number) => new Promise<void>((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      signal.removeEventListener('abort', onAbort);
      reject(aborted());
    };
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', onAbort);
      resolve();
    }, durationMs);
    signal.addEventListener('abort', onAbort, { once: true });
    if (signal.aborted) onAbort();
  });
  while (true) {
    if (signal.aborted) throw aborted();
    try {
      const result = await readResult();
      if (signal.aborted) throw aborted();
      if (['completed', 'failed', 'cancelled'].includes(result.status) ||
          (result.status === 'paused' && result.summary?.autoResumePending !== true)) {
        // Let the final SSE frame arrive before the result fallback wins.
        await wait(settlementGraceMs);
        return result;
      }
    } catch {
      if (signal.aborted) throw aborted();
      // A transient result read must not fail an otherwise healthy SSE stream.
    }
    await wait(pollIntervalMs);
  }
}

export function isRunTransportError(error: unknown): boolean {
  const message = error instanceof Error ? error.message : String(error);
  return /load failed|failed to fetch|network.*(?:error|fail)|connection.*(?:reset|closed|refused)|无法订阅.*[（(](?:502|503|504)[）)]/i.test(message);
}

/** Repair old client-only failures once an authoritative snapshot arrives. */
export function recoverRunTransportFailure(run: RunTimeline, status: RunStatus): RunTimeline {
  if (run.status !== 'failed' || status === 'failed' || run.summary?.status === 'failed' ||
      !run.items.some((item) => item.type === 'error' && isRunTransportError(item.content))) return run;
  return {
    ...run,
    status,
    finishedAt: status === 'completed' || status === 'cancelled' ? run.finishedAt : undefined,
    finalAnswerReady: status === 'completed',
    items: run.items.filter((item) => !(item.type === 'error' && isRunTransportError(item.content))),
  };
}

/** A lost SSE connection does not determine the backend Run outcome. */
export function observeRunCompletion<T>(
  eventStream: Promise<void>,
  result: Promise<T>,
  receivedTerminalEvent: () => boolean,
  signal: AbortSignal,
): Promise<T | undefined> {
  const stream = eventStream.then(
    () => receivedTerminalEvent() ? undefined : result,
    (error: unknown) => {
      if (signal.aborted || !isRunTransportError(error)) throw error;
      return result;
    },
  );
  return Promise.race([stream, result]);
}

/** Consume framed Harness events without letting observer failures disappear. */
export async function consumeHarnessEventStream(
  body: ReadableStream<Uint8Array>,
  onEvent: (event: HarnessEvent) => boolean | void,
): Promise<void> {
  const reader = body.getReader();
  const decoder = new TextDecoder();
  let buffer = '';

  const consumeRecord = (record: string): boolean | void => {
    const dataLines = record
      .split(/\r?\n/)
      .filter((line) => line.startsWith('data:'))
      .map((line) => line.slice(5).trimStart());
    if (!dataLines.length) return;
    let event: HarnessEvent;
    try {
      event = JSON.parse(dataLines.join('\n')) as HarnessEvent;
    } catch {
      // Ignore comments and malformed partial frames; the server emits JSON frames.
      return;
    }
    return onEvent(event);
  };

  try {
    while (true) {
      const { value, done } = await reader.read();
      buffer += decoder.decode(value || new Uint8Array(), { stream: !done });
      const records = buffer.split(/\r?\n\r?\n/);
      buffer = records.pop() || '';
      for (const record of records) {
        const shouldContinue = consumeRecord(record);
        if (shouldContinue === false) {
          // Some WebView fetch implementations do not settle cancel() until the
          // server closes the long-lived SSE response. The terminal event is
          // already authoritative, so finish the Run without waiting on I/O.
          void reader.cancel().catch(() => undefined);
          return;
        }
      }
      if (done) break;
    }
    if (buffer.trim()) consumeRecord(buffer);
  } finally {
    reader.releaseLock();
  }
}
