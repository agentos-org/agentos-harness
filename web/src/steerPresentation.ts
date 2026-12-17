import type { ChatMessage } from './types';
import { runDurationMs, type RunTimeline } from './runTimeline.ts';

/** Steering continues a run; its newest instruction owns the inline process. */
export function ownsRunTimeline(message: ChatMessage, run: RunTimeline, messages: ChatMessage[]): boolean {
  const linked = run.runId ? messages.filter((item) => item.role === 'user' && item.runId === run.runId) : [];
  const owner = linked[linked.length - 1];
  return owner ? owner.id === message.id : run.promptMessageId === message.id;
}

export function showSteeredRun(run: RunTimeline, instruction?: {commandId: string; input: string; timestamp: string}): RunTimeline {
  const boundaries = run.steerBoundaries || [];
  const steerBoundaries = instruction && !boundaries.some((entry) => entry.commandId === instruction.commandId)
    ? [...boundaries, {...instruction, elapsedMs: runDurationMs(run, Date.parse(instruction.timestamp))}]
    : boundaries;
  return {...run, steerBoundaries, status: 'running', collapsed: false, manuallyControlled: false,
    finalAnswerReady: false, finishedAt: undefined};
}

/** Project one run into chronological sections separated by steering messages. */
export function timelineForMessage(message: ChatMessage, run: RunTimeline, messages: ChatMessage[], now = Date.now()): RunTimeline | undefined {
  const users = messages.filter((item) => item.role === 'user' &&
    (item.id === run.promptMessageId || Boolean(run.runId && item.runId === run.runId)));
  const index = users.findIndex((item) => item.id === message.id);
  if (index < 0) return undefined;
  if (users.length === 1) return run;
  const boundaryAt = (item: ChatMessage, position: number) => {
    if (position === 0) return {timestamp: -Infinity, elapsedMs: 0};
    const boundary = (run.steerBoundaries || []).find((entry) => item.steerCommandId
      ? entry.commandId === item.steerCommandId : entry.input === item.content);
    return {timestamp: Date.parse(boundary?.timestamp || item.steeredAt || item.createdAt), elapsedMs: boundary?.elapsedMs};
  };
  const first = boundaryAt(message, index);
  const following = users[index + 1];
  const next = following ? boundaryAt(following, index + 1) : undefined;
  const start = first.timestamp;
  const end = next?.timestamp ?? Infinity;
  const elapsedEnd = next ? next.elapsedMs : runDurationMs(run, now);
  const stopped = ['paused', 'completed', 'failed', 'cancelled'].includes(run.status);
  const fallbackEnd = next?.timestamp ?? (stopped
    ? Date.parse(run.finishedAt || run.summary?.lastActivityAt || run.executionTimingAt || message.createdAt)
    : now);
  const steerSegmentDurationMs = Math.max(0, first.elapsedMs !== undefined && elapsedEnd !== undefined
    ? elapsedEnd - first.elapsedMs
    : fallbackEnd - (index === 0 ? Date.parse(run.startedAt) : start));
  const byId = new Map(run.items.map((item) => [item.id, item]));
  const items = run.items.filter((item) => {
    // Keep late results beside the tool call that produced them.
    const parent = item.parentId ? byId.get(item.parentId) : undefined;
    const timestamp = Date.parse(parent?.startedAt || item.startedAt);
    return timestamp >= start && timestamp < end;
  });
  const desktopActions = run.desktopActions?.filter((action) => {
    const timestamp = Date.parse(action.timestamp);
    return timestamp >= start && timestamp < end;
  });
  if (index === users.length - 1) return {...run, items, desktopActions, steerSegmentDurationMs};
  return {...run, items, desktopActions, steerSegmentDurationMs, historyMessageId: message.id,
    status: 'completed', collapsed: !(run.expandedSteerSegments || []).includes(message.id),
    answer: '', finalAnswerReady: false, pauseError: undefined,
    detailsLoading: run.detailsLoading, finishedAt: next && Number.isFinite(next.timestamp) ? new Date(next.timestamp).toISOString() : undefined};
}
