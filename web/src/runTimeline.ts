import type { HarnessEvent, HarnessRunSummary, RunStatus, VerificationResult } from './types';
import { desktopActionFromEvent, type DesktopAction } from './desktopActions.ts';

export type RunTimelineItemType =
  | 'reasoning'
  | 'toolCall'
  | 'toolResult'
  | 'modelRequest'
  | 'skillSelection'
  | 'systemDecision'
  | 'assistantMessage'
  | 'error';

export type RunTimelineItemStatus = 'running' | 'waitingForApproval' | 'success' | 'error' | 'cancelled';

export interface ToolExecutionProgress {
  message?: string;
  completed?: number;
  total?: number;
  event?: string;
  data?: unknown;
  timestamp: string;
}

export function toolProgressLabel(progress: ToolExecutionProgress | undefined, locale: 'zh' | 'en'): string {
  if (!progress) return '';
  const count = progress.completed !== undefined
    ? progress.total !== undefined ? `${progress.completed} / ${progress.total}`
      : `${locale === 'zh' ? '已完成' : 'Completed'} ${progress.completed}`
    : '';
  return [progress.message, count].filter(Boolean).join(' · ');
}

export interface RunTimelineItem {
  id: string;
  type: RunTimelineItemType;
  status: RunTimelineItemStatus;
  startedAt: string;
  finishedAt?: string;
  collapsed: boolean;
  manuallyControlled: boolean;
  content: string;
  parentId?: string;
  callId?: string;
  toolId?: string;
  functionName?: string;
  arguments?: unknown;
  value?: unknown;
  progress?: ToolExecutionProgress;
}

export interface RunTimeline {
  id: string;
  threadId: string;
  promptMessageId: string;
  prompt: string;
  turnId?: string;
  runId?: string;
  modelId?: string;
  lastSequence?: number;
  appliedSequenceRanges?: [number, number][];
  reasoningCompletionItemId?: string;
  /** Archived response for the current model request; completion events update it in place. */
  modelResponseItemId?: string;
  activeSkills?: {skillId: string; version: string}[];
  skillRoutingReason?: string;
  skillRoutingMode?: string;
  continuationPending?: boolean;
  steerBoundaries?: {commandId?: string; input: string; timestamp: string; elapsedMs?: number}[];
  steerSegmentDurationMs?: number;
  expandedSteerSegments?: string[];
  /** A derived view of earlier activity, not an independent backend run. */
  historyMessageId?: string;
  pauseError?: string;
  executionDurationMs?: number;
  executionActiveSince?: string | null;
  executionTimingAt?: string;
  status: RunStatus;
  startedAt: string;
  finishedAt?: string;
  items: RunTimelineItem[];
  desktopActions?: DesktopAction[];
  answer: string;
  finalAnswerReady: boolean;
  timeToFirstVisibleOutputMs?: number;
  collapsed: boolean;
  manuallyControlled: boolean;
  summary?: HarnessRunSummary;
  detailsLoading?: boolean;
  detailsLoaded?: boolean;
  detailsLoadError?: string;
}

/** Restore acceptance evidence when a reconnect obtains a snapshot before SSE. */
export function applyVerificationSnapshot(
  run: RunTimeline,
  verification?: VerificationResult | null,
  observedAt = new Date().toISOString(),
): RunTimeline {
  if (!verification) return run;
  const serialized = JSON.stringify(verification);
  const matching = run.items.find((item) => item.content === 'verification' && JSON.stringify(item.value) === serialized);
  if (matching?.finishedAt) return run;
  const id = matching?.id || 'verification-completion';
  const previous = matching || run.items.find((item) => item.id === id);
  const startedAt = previous && (matching || previous.status === 'running')
    ? previous.startedAt : run.finishedAt || observedAt;
  const end = run.finishedAt || observedAt;
  const finishedAt = Date.parse(end) < Date.parse(startedAt) ? startedAt : end;
  return {
    ...run,
    items: [...run.items.filter((item) => item.id !== id), {
      id, type: 'systemDecision', content: 'verification',
      status: verification.status === 'pass' ? 'success' : 'error',
      startedAt, finishedAt,
      collapsed: previous?.manuallyControlled ? previous.collapsed : false,
      manuallyControlled: previous?.manuallyControlled || false,
      value: verification,
    }],
  };
}

export function createRunTimeline(options: {
  id: string;
  threadId: string;
  promptMessageId: string;
  prompt: string;
  startedAt?: string;
}): RunTimeline {
  return {
    ...options,
    startedAt: options.startedAt || new Date().toISOString(),
    status: 'queued',
    items: [],
    answer: '',
    finalAnswerReady: false,
    collapsed: false,
    manuallyControlled: false,
  };
}

export function shouldShowThinkingPlaceholder(
  run: Pick<RunTimeline, 'status' | 'items' | 'answer'>,
): boolean {
  return run.status === 'running' && run.items.length === 0 && !run.answer.trim();
}

/** Do not advance a finished entry when a restored record has no end time. */
export function timelineItemDurationMs(
  item: Pick<RunTimelineItem, 'status' | 'startedAt' | 'finishedAt'>,
  now: number,
): number | undefined {
  const startedAt = Date.parse(item.startedAt);
  const active = item.status === 'running' || item.status === 'waitingForApproval';
  const endedAt = item.finishedAt ? Date.parse(item.finishedAt) : active ? now : NaN;
  return Number.isFinite(startedAt) && Number.isFinite(endedAt)
    ? Math.max(0, endedAt - startedAt)
    : undefined;
}

/** A delayed thread snapshot must not undo a newer run lifecycle event. */
export function reconcileRunSummary(
  run: RunTimeline,
  summary: HarnessRunSummary,
  status: RunStatus,
  observerSuspended = false,
): {status: RunStatus; summary?: HarnessRunSummary; continuationPending?: boolean; stale: boolean} {
  const incomingAt = Date.parse(summary.lastActivityAt || '');
  const knownTimes = [run.executionTimingAt, run.summary?.lastActivityAt]
    .map((value) => Date.parse(value || ''))
    .filter(Number.isFinite);
  if (Number.isFinite(incomingAt) && knownTimes.some((time) => time > incomingAt)) {
    return {status: run.status, summary: run.summary, continuationPending: run.continuationPending, stale: true};
  }
  const autoResume = summary.autoResumePending === true;
  const effectiveStatus = observerSuspended && run.status === 'paused' ? 'paused'
    : ['completed', 'failed', 'cancelled'].includes(run.status) ? run.status
      : (autoResume || run.continuationPending) && status === 'paused' ? 'running'
        : status;
  return {status: effectiveStatus, summary, continuationPending: autoResume, stale: false};
}

/** Apply a confirmed pause even if the live observer never receives run.paused. */
export function pauseRunTimeline(
  run: RunTimeline,
  pausedAt: string,
  summary = run.summary,
  pauseError = run.pauseError,
): RunTimeline {
  return {
    ...run,
    status: 'paused',
    continuationPending: false,
    summary,
    pauseError,
    items: run.items.flatMap((item) => {
      if (item.type === 'error' && isExecutionControlInterruption(item.content)) return [];
      const interruptedModelRequest = item.type === 'modelRequest' &&
        isExecutionControlInterruption(asObject(item.value) || {});
      if (item.status !== 'running' && item.status !== 'waitingForApproval' && !interruptedModelRequest) return [item];
      return [{
        ...item,
        status: 'cancelled',
        finishedAt: item.finishedAt || pausedAt,
        ...(interruptedModelRequest ? { value: { ...asObject(item.value), error: undefined } } : {}),
        collapsed: item.type === 'reasoning' ? false : item.manuallyControlled ? item.collapsed : true,
      }];
    }),
  };
}

/** Duration of execution segments; paused/offline time never advances it. */
export function runDurationMs(run: RunTimeline, now: number): number {
  if (run.steerSegmentDurationMs !== undefined) return run.steerSegmentDurationMs;
  const summary = run.summary;
  const useSummary = typeof summary?.executionDurationMs === 'number' &&
    (typeof run.executionDurationMs !== 'number' || summary!.executionDurationMs! > run.executionDurationMs ||
      !run.executionTimingAt || Date.parse(summary.lastActivityAt || '') >= Date.parse(run.executionTimingAt));
  const elapsed = useSummary ? summary!.executionDurationMs : run.executionDurationMs;
  const activeSince = useSummary ? summary!.executionActiveSince : run.executionActiveSince;
  if (typeof elapsed === 'number') {
    const isExecuting = run.status === 'running' || run.status === 'waitingForApproval';
    return Math.max(0, elapsed + (isExecuting && activeSince ? Math.max(0, now - Date.parse(activeSince)) : 0));
  }
  const end = run.finishedAt || (run.status === 'paused' ? summary?.lastActivityAt || run.startedAt : undefined);
  return Math.max(0, (end ? Date.parse(end) : now) - Date.parse(run.startedAt));
}

export function applyRunTimelineEvent(run: RunTimeline, event: HarnessEvent): RunTimeline {
  // Live SSE and historical replay may overlap. Keep compact sequence ranges
  // so duplicate deltas are ignored without dropping unseen older events.
  const ranges = run.appliedSequenceRanges || [];
  if (ranges.some(([first, last]) => event.sequence >= first && event.sequence <= last)) return run;
  const merged: [number, number][] = [];
  for (const range of [...ranges, [event.sequence, event.sequence] as [number, number]].sort((a, b) => a[0] - b[0])) {
    const previous = merged[merged.length - 1];
    if (previous && range[0] <= previous[1] + 1) previous[1] = Math.max(previous[1], range[1]);
    else merged.push([...range]);
  }
  const timestamp = event.timestamp || new Date().toISOString();
  let next: RunTimeline = {
    ...run,
    appliedSequenceRanges: merged,
    turnId: event.turnId || run.turnId,
    runId: event.runId || run.runId,
    lastSequence: Math.max(run.lastSequence || 0, event.sequence),
  };
  const data = event.data || {};
  const desktopAction = desktopActionFromEvent(event);
  if (desktopAction && !next.desktopActions?.some((action) => action.id === desktopAction.id)) {
    next.desktopActions = [...(next.desktopActions || []), desktopAction];
  }
  const freezesTiming = ['run.paused', 'turn.paused', 'run.completed', 'run.failed', 'run.cancelled'].includes(event.type);
  const accruedBeforeEvent = freezesTiming ? runDurationMs(run, Date.parse(timestamp)) : 0;
  if (typeof data.executionDurationMs === 'number' &&
      (!next.executionTimingAt || Date.parse(timestamp) >= Date.parse(next.executionTimingAt))) {
    next.executionDurationMs = Math.max(0, data.executionDurationMs, accruedBeforeEvent);
    next.executionActiveSince = typeof data.executionActiveSince === 'string' ? data.executionActiveSince : null;
    next.executionTimingAt = timestamp;
  }

  switch (event.type) {
    case 'skill.activated':
      next.skillRoutingMode = readString(asObject(data.routing)?.mode);
      next.skillRoutingReason = readString(asObject(data.routing)?.reason);
      next.activeSkills = Array.isArray(data.records) ? data.records.map((record) => ({
        skillId: readString(asObject(record)?.skillId),
        version: readString(asObject(record)?.version),
      })).filter((record) => record.skillId) : [];
      next = appendItem(next, {
        id: `skill-selection-${event.eventId}`, type: 'skillSelection', status: 'success',
        startedAt: timestamp, finishedAt: timestamp, collapsed: true,
        manuallyControlled: false, content: next.skillRoutingReason || '',
        value: { activeSkills: next.activeSkills, skillRoutingMode: next.skillRoutingMode, skillRoutingReason: next.skillRoutingReason },
      });
      break;
    case 'skill.resolution_failed':
      next = appendItem(next, {
        id: `skill-error-${event.eventId}`, type: 'error', status: 'error',
        startedAt: timestamp, finishedAt: timestamp, collapsed: false,
        manuallyControlled: false, content: readString(data.message),
      });
      break;
    case 'model.selected': {
      if (data.subagent !== true) break;
      const call = findToolCall(next, event.callId || undefined, 'harness_delegate_task');
      if (call) next = updateToolCall(next, call.id, { value: data });
      break;
    }
    case 'command.queued':
      next.status = 'queued';
      break;
    case 'run.started':
      next.status = 'running';
      next.continuationPending = false;
      next.startedAt = timestamp;
      break;
    case 'run.resumed':
      next.pauseError = undefined;
    case 'turn.resumed':
    case 'turn.steered':
      if (event.type === 'turn.steered') {
        const commandId = readString(data.commandId);
        const previous = next.steerBoundaries || [];
        const boundary = {
          commandId,
          input: readString(data.instruction) || '',
          timestamp,
          elapsedMs: typeof data.executionDurationMs === 'number'
            ? data.executionDurationMs + (typeof data.executionActiveSince === 'string'
              ? Math.max(0, Date.parse(timestamp) - Date.parse(data.executionActiveSince))
              : 0)
            : undefined,
        };
        next.steerBoundaries = commandId && previous.some((entry) => entry.commandId === commandId)
          ? previous.map((entry) => entry.commandId === commandId ? boundary : entry)
          : [...previous, boundary];
        next = finishActiveReasoning(next, timestamp, 'cancelled');
      }
      next.collapsed = false;
      next.manuallyControlled = false;
      next.finalAnswerReady = false;
      next.finishedAt = undefined;
      next.status = 'running';
      next.continuationPending = false;
      break;
    case 'turn.started':
      next.status = 'running';
      next.continuationPending = false;
      break;
    case 'approval.required': {
      const call = asObject(data.functionCall);
      const functionName = readString(data.functionName) || readString(call?.name) || 'Tool call';
      const callId = scopedActivityCallId(data, event.callId || readString(data.callId) || readString(call?.id));
      next.status = 'waitingForApproval';
      next = upsertToolCall(next, {
        id: `tool-${callId || event.sequence}`,
        callId,
        toolId: readString(data.toolId),
        functionName,
        arguments: data.arguments ?? call?.arguments,
        status: 'waitingForApproval',
        startedAt: timestamp,
      });
      break;
    }
    case 'run.paused':
      next.pauseError = readString(asObject(data.error)?.message) || next.pauseError;
      next = data.autoResumePending === true
        ? { ...next, status: 'running', continuationPending: true }
        : pauseRunTimeline(next, timestamp);
      break;
    case 'run.verification':
    case 'decision.recorded': {
      const verification = event.type === 'run.verification';
      const checking = verification && event.lifecycle === 'started';
      const itemId = verification ? `verification-${event.stepId || 'completion'}` : `decision-${event.eventId}`;
      const previous = verification ? next.items.find((item) => item.id === itemId) : undefined;
      // A snapshot can arrive before replay catches up with an older start event.
      if (checking && previous?.finishedAt && Date.parse(timestamp) <= Date.parse(previous.finishedAt)) break;
      const preserveStart = previous && !checking && (
        previous.status === 'running' ||
        Boolean(previous.finishedAt && Date.parse(timestamp) <= Date.parse(previous.finishedAt) &&
          Date.parse(previous.startedAt) <= Date.parse(timestamp))
      );
      if (verification) { next.finalAnswerReady = false; next.collapsed = false; next = {...next, items: next.items.filter(item => item.id !== itemId)}; }
      // A final explanation or blocker has no delivery verdict to display.
      if (verification && data.phase === 'not_applicable') break;
      next = appendItem(next, {
        id: itemId,
        type: 'systemDecision',
        status: checking ? 'running' : verification && data.status !== 'pass' ? 'error' : 'success',
        startedAt: preserveStart ? previous.startedAt : timestamp,
        finishedAt: checking ? undefined : timestamp,
        collapsed: previous?.manuallyControlled ? previous.collapsed : !verification,
        manuallyControlled: previous?.manuallyControlled || false,
        content: verification ? 'verification' : 'decisionRecord', value: data,
      });
      break;
    }
    case 'run.complexity_classified': {
      if (data.classifier !== 'system_one' &&
          (!data.fallbackReason || data.fallbackReason === 'model_not_selected')) break;
      const durationMs = typeof data.durationMs === 'number' && Number.isFinite(data.durationMs)
        ? Math.max(0, data.durationMs)
        : 0;
      const startedAtMs = Date.parse(timestamp) - durationMs;
      next = appendItem(next, {
        id: `system-decision-${event.eventId}`,
        type: 'systemDecision',
        status: event.lifecycle === 'failed' ? 'error' : 'success',
        startedAt: Number.isFinite(startedAtMs) ? new Date(startedAtMs).toISOString() : timestamp,
        finishedAt: timestamp,
        collapsed: true,
        manuallyControlled: false,
        content: 'complexity',
        value: data,
      });
      break;
    }
    case 'context.selected': {
      const selection = asObject(data.toolSelection);
      if (selection?.selector !== 'system_one') break;
      if (selection.fallbackReason === 'decision_model_not_selected' ||
          selection.fallbackReason === 'disabled_by_user') break;
      const durationMs = typeof data.selectionDurationMs === 'number' && Number.isFinite(data.selectionDurationMs)
        ? Math.max(0, data.selectionDurationMs)
        : 0;
      const startedAtMs = Date.parse(timestamp) - durationMs;
      next = appendItem(next, {
        id: `system-selection-${event.eventId}`,
        type: 'systemDecision',
        status: event.lifecycle === 'failed' ? 'error' : 'success',
        startedAt: Number.isFinite(startedAtMs) ? new Date(startedAtMs).toISOString() : timestamp,
        finishedAt: timestamp,
        collapsed: true,
        manuallyControlled: false,
        content: 'toolSelection',
        value: data,
      });
      break;
    }
    case 'agent.chunk':
      if (event.lifecycle === 'failed' && isExecutionControlInterruption(data)) {
        next = finishActiveReasoning(next, timestamp, 'cancelled');
        break;
      }
      next = applyAgentChunk(next, event, timestamp);
      if (
        next.timeToFirstVisibleOutputMs === undefined &&
        event.lifecycle === 'delta' &&
        isVisibleOutputChunk(data)
      ) {
        next.timeToFirstVisibleOutputMs = Math.max(0, Date.parse(timestamp) - Date.parse(next.startedAt));
      }
      break;
    case 'agent.function_call': {
      const call = asObject(data.functionCall);
      const functionName = readString(call?.name) || readString(data.functionName) || 'Tool call';
      const callId = event.callId || readString(call?.id) || `call-${event.sequence}`;
      next = finishActiveReasoning(next, timestamp, 'success');
      next = moveAnswerToTimeline(next, timestamp, `assistant-${callId}`);
      next = upsertToolCall(next, {
        id: `tool-${callId}`,
        callId,
        functionName,
        arguments: call?.arguments ?? data.arguments,
        status: 'running',
        startedAt: timestamp,
      });
      break;
    }
    case 'tool.started': {
      const call = asObject(data.functionCall);
      const callId = scopedActivityCallId(data, event.callId || readString(data.callId) || readString(call?.id));
      const functionName = readString(data.functionName) || readString(call?.name) || 'Tool call';
      next = finishActiveReasoning(next, timestamp, 'success');
      next = upsertToolCall(next, {
        id: `tool-${callId || event.sequence}`,
        callId,
        toolId: readString(data.toolId),
        functionName,
        arguments: data.arguments ?? call?.arguments,
        status: 'running',
        startedAt: timestamp,
      });
      break;
    }
    case 'tool.data': {
      const callId = scopedActivityCallId(data, event.callId || readString(data.callId));
      const toolCall = findToolCall(next, callId, readString(data.functionName));
      if (toolCall && toolCall.status === 'running') {
        const reported = asObject(data.progress);
        if (reported) {
          if (readString(reported.event).toLowerCase() === 'heartbeat') break;
          const facts = asObject(reported.data);
          const completed = finiteProgressNumber(reported.completed ?? facts?.completed);
          const total = finiteProgressNumber(reported.total ?? facts?.total);
          const progress: ToolExecutionProgress = {
            message: readString(reported.message) || readString(facts?.message) || undefined,
            completed,
            // Invalid totals cannot produce a percentage or progress bar.
            total: total !== undefined && total > 0 && (completed === undefined || total >= completed) ? total : undefined,
            event: readString(reported.event) || undefined,
            data: reported.data,
            timestamp,
          };
          next = updateToolCall(next, toolCall.id, {progress});
          if (reported.data !== undefined) {
            next = upsertToolResult(next, toolCall, valueToText(reported.data), 'running', timestamp,
              false, reported.data, 'process');
          }
          break;
        }
        const processText = valueToText(data.data ?? data.output ?? data.text ?? data.result);
        if (processText) next = upsertToolResult(next, toolCall, processText, 'running', timestamp, true, data.data ?? data.output ?? data.text ?? data.result, 'process');
      }
      break;
    }
    case 'tool.completed': {
      const callId = scopedActivityCallId(data, event.callId || readString(data.callId));
      const functionName = readString(data.functionName);
      let toolCall = findToolCall(next, callId, functionName);
      if (!toolCall) {
        next = upsertToolCall(next, {
          id: `tool-${callId || event.sequence}`,
          callId,
          toolId: readString(data.toolId),
          functionName: functionName || 'Tool call',
          status: 'running',
          startedAt: timestamp,
        });
        toolCall = findToolCall(next, callId, functionName);
      }
      if (!toolCall) break;
      next = updateToolCall(next, toolCall.id, {
        status: 'success',
        finishedAt: timestamp,
        toolId: readString(data.toolId) || toolCall.toolId,
        functionName: functionName || toolCall.functionName,
      });
      const processOutput = next.items.find((item) => item.id === `tool-process-${toolCall.callId || toolCall.id}`);
      if (processOutput) {
        next = updateToolResultStatus(next, processOutput.id, 'success', timestamp);
      }
      if (data.result !== undefined) {
        next = upsertToolResult(next, toolCall, valueToText(data.result), 'success', timestamp, false, data.result, 'result');
      }
      break;
    }
    case 'tool.failed':
    case 'tool.cancelled': {
      const callId = scopedActivityCallId(data, event.callId || readString(data.callId));
      const functionName = readString(data.functionName);
      const current = findToolCall(next, callId, functionName);
      const status = event.type === 'tool.cancelled' ? 'cancelled' : 'error';
      if (current) {
        next = updateToolCall(next, current.id, { status, finishedAt: timestamp });
        const processOutput = next.items.find((item) => item.id === `tool-process-${current.callId || current.id}`);
        if (processOutput) next = updateToolResultStatus(next, processOutput.id, status, timestamp);
        const detail = errorText(data);
        if (detail) next = upsertToolResult(next, current, detail, status, timestamp, false, undefined, 'result');
      } else {
        next = appendItem(next, {
          id: `error-${event.eventId}`,
          type: 'error',
          status: status === 'cancelled' ? 'cancelled' : 'error',
          startedAt: timestamp,
          finishedAt: timestamp,
          collapsed: true,
          manuallyControlled: false,
          content: errorText(data) || functionName || 'Tool call failed',
        });
      }
      break;
    }
    case 'agent.message': {
      const content = readString(data.content);
      if (content) {
        next = reconcileModelResponse(next, content);
        next = finishActiveReasoning(next, timestamp, 'success');
        if (next.timeToFirstVisibleOutputMs === undefined) {
          next.timeToFirstVisibleOutputMs = Math.max(0, Date.parse(timestamp) - Date.parse(next.startedAt));
        }
      }
      break;
    }
    case 'model.request_timing': {
      next = finishActiveReasoning(next, timestamp, 'success');
      const durationMs = typeof data.durationMs === 'number' && Number.isFinite(data.durationMs)
        ? Math.max(0, data.durationMs)
        : 0;
      const requestStartedAt = readString(data.requestStartedAt);
      const requestStartedAtMs = Date.parse(requestStartedAt);
      const firstOutputMs = typeof data.timeToFirstVisibleOutputMs === 'number' && Number.isFinite(data.timeToFirstVisibleOutputMs)
        ? Math.max(0, data.timeToFirstVisibleOutputMs)
        : undefined;
      if (next.timeToFirstVisibleOutputMs === undefined && firstOutputMs !== undefined) {
        const visibleAt = Number.isFinite(requestStartedAtMs) ? requestStartedAtMs + firstOutputMs : Date.parse(timestamp);
        next.timeToFirstVisibleOutputMs = Math.max(0, visibleAt - Date.parse(next.startedAt));
      }
      const calculatedStart = Date.parse(timestamp) - durationMs;
      const pendingRequest = [...next.items].reverse().find((item) => item.type === 'modelRequest' && item.status === 'running');
      const requestItem: RunTimelineItem = {
        id: pendingRequest?.id || `model-request-${event.eventId}`,
        type: 'modelRequest',
        status: isExecutionControlInterruption(data)
          ? 'cancelled'
          : event.lifecycle === 'failed' ? 'error' : 'success',
        startedAt: Number.isFinite(calculatedStart) ? new Date(calculatedStart).toISOString() : timestamp,
        finishedAt: timestamp,
        collapsed: pendingRequest?.collapsed ?? true,
        manuallyControlled: pendingRequest?.manuallyControlled ?? false,
        content: readString(data.displayModelName),
        value: { ...asObject(pendingRequest?.value), ...data },
      };
      next = pendingRequest
        ? { ...next, items: next.items.map((item) => item.id === pendingRequest.id ? requestItem : item) }
        : appendItem(next, requestItem);
      break;
    }
    case 'agent.done': {
      const output = readString(data.output);
      next.answer = output || next.answer;
      next.finalAnswerReady = data.verificationPending !== true;
      next.collapsed = data.verificationPending !== true;
      break;
    }
    case 'agent.error':
      if (data.code === 'model_receipt_reconciliation_required' || data.code === 'tool_receipt_reconciliation_required' || data.code === 'no_progress') {
        next.pauseError = readString(data.message);
      }
      if (isExecutionControlInterruption(data)) {
        next = finishActiveReasoning(next, timestamp, 'cancelled');
      } else {
        next = appendError(next, event, timestamp);
      }
      break;
    case 'run.completed':
      next = settleRunTimeline(next, 'completed', timestamp, readString(data.output));
      break;
    case 'run.failed':
      next = settleRunTimeline(next, 'failed', timestamp, readString(data.output), errorText(data), event);
      break;
    case 'run.cancelled':
    case 'turn.cancelled':
      next = settleRunTimeline(next, 'cancelled', timestamp, undefined, readString(data.reason), event);
      break;
  }

  return next;
}

function finiteProgressNumber(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : undefined;
}

/** Loading old details must not replay lifecycle transitions into current state. */
export function applyRunTimelineHistoryEvent(run: RunTimeline, event: HarnessEvent): RunTimeline {
  const next = applyRunTimelineEvent(run, event);
  if (!run.summary || Date.parse(event.timestamp) > Date.parse(run.summary.lastActivityAt || '')) return next;
  return { ...next, status: run.status, continuationPending: run.continuationPending, startedAt: run.startedAt };
}

export function settleRunTimelineFromSummary(
  run: RunTimeline,
  status: Extract<RunStatus, 'completed' | 'failed' | 'cancelled'>,
  summary?: HarnessRunSummary | null,
  answer?: string,
  error?: string,
): RunTimeline {
  const finishedAt = summary?.completedAt || run.finishedAt || summary?.lastActivityAt || new Date().toISOString();
  const settled = settleRunTimeline({ ...run, summary: summary || run.summary }, status, finishedAt, answer, error);
  return { ...settled, detailsLoading: false };
}

export function settleRunTimeline(
  run: RunTimeline,
  status: Extract<RunStatus, 'completed' | 'failed' | 'cancelled'>,
  finishedAt = new Date().toISOString(),
  answer?: string,
  error?: string,
  event?: HarnessEvent,
): RunTimeline {
  const answerWasAlreadyFinal = run.finalAnswerReady;
  let next: RunTimeline = {
    ...run,
    status,
    continuationPending: false,
    finishedAt,
    ...(answer ? { answer } : status === 'completed' && run.answer.trim() ? { answer: run.answer } : {}),
    finalAnswerReady: status === 'completed' || run.finalAnswerReady,
    items: run.items.map((item) => {
      if (item.status !== 'running' && item.status !== 'waitingForApproval') return item;
      const itemStatus: RunTimelineItemStatus = status === 'failed' && (item.type === 'reasoning' || item.type === 'toolCall' || item.type === 'toolResult' || item.type === 'modelRequest')
        ? 'error'
        : status === 'cancelled'
          ? 'cancelled'
          : 'success';
      return {
        ...item,
        status: itemStatus,
        finishedAt,
        collapsed: item.type === 'reasoning'
          ? false
          : item.manuallyControlled ? item.collapsed : true,
      };
    }).filter((item) => !(item.type === 'reasoning' && !item.content.trim() && !item.manuallyControlled)),
    collapsed: status === 'completed' && !answerWasAlreadyFinal
      ? true
      : run.manuallyControlled ? run.collapsed : true,
  };

  if (status === 'failed' && error && !next.items.some((item) =>
    item.type === 'error' && sameError(item.content, error)
  )) {
    const source = event?.eventId || run.runId || run.id;
    next = appendItem(next, {
      id: `run-error-${source}`,
      type: 'error',
      status: 'error',
      startedAt: finishedAt,
      finishedAt,
      collapsed: false,
      manuallyControlled: false,
      content: error,
    });
  }

  return next;
}

function sameError(left: string, right: string): boolean {
  return errorIdentity(left) === errorIdentity(right);
}

function errorIdentity(value: string): string {
  const normalized = value.trim();
  const separator = normalized.indexOf(': ');
  if (separator <= 0) return normalized;
  const prefix = normalized.slice(0, separator);
  return /^[a-z][a-z0-9_.-]*$/i.test(prefix) && /[_-]/.test(prefix)
    ? normalized.slice(separator + 2).trim()
    : normalized;
}

export type RunTimelineDisplayRow =
  | { kind: 'progressMessage'; item: RunTimelineItem }
  | { kind: 'activityGroup'; id: string; items: RunTimelineItem[] }
  | { kind: 'standalone'; item: RunTimelineItem };

function isTimelineActivity(item: RunTimelineItem): boolean {
  return item.type === 'toolCall' ||
    item.type === 'modelRequest' ||
    item.type === 'systemDecision' ||
    item.type === 'skillSelection';
}

/** Group adjacent tool/model activity between assistant text messages. */
export function groupRunTimelineItems(items: RunTimelineItem[]): RunTimelineDisplayRow[] {
  const rows: RunTimelineDisplayRow[] = [];
  let activityItems: RunTimelineItem[] = [];
  const flushActivity = () => {
    if (activityItems.length === 1) {
      rows.push({ kind: 'standalone', item: activityItems[0] });
      activityItems = [];
      return;
    }
    if (activityItems.length > 1) {
      rows.push({
        kind: 'activityGroup',
        id: activityItems[0].id,
        items: activityItems,
      });
      activityItems = [];
    }
  };

  for (const item of items) {
    if (item.parentId) continue;
    if (isTimelineActivity(item)) {
      activityItems.push(item);
      continue;
    }

    flushActivity();
    rows.push(item.type === 'assistantMessage'
      ? { kind: 'progressMessage', item }
      : { kind: 'standalone', item });
  }

  flushActivity();
  return rows;
}

export function toggleRunTimeline(run: RunTimeline): RunTimeline {
  return { ...run, collapsed: !run.collapsed, manuallyControlled: true };
}

export function toggleRunTimelineItem(run: RunTimeline, itemId: string): RunTimeline {
  return {
    ...run,
    items: run.items.map((item) => item.id === itemId
      ? { ...item, collapsed: !item.collapsed, manuallyControlled: true }
      : item),
  };
}

function applyAgentChunk(run: RunTimeline, event: HarnessEvent, timestamp: string): RunTimeline {
  let next = run;
  const data = event.data || {};
  const kind = readString(data.kind);

  if (kind === 'output_limit_recovery' && event.lifecycle === 'info') {
    const request = [...next.items].reverse().find(item => item.type === 'modelRequest');
    return {
      ...next, answer: '', modelResponseItemId: undefined,
      items: next.items.map(item => item === request
        ? { ...item, value: { ...asObject(item.value), outputRecovery: data.strategy || data.stage } }
        : item),
    };
  }

  if (event.lifecycle === 'started') {
    next = moveAnswerToTimeline(next, timestamp, `assistant-before-${event.eventId}`);
    next.modelResponseItemId = undefined;
    next.status = 'running';
    return appendItem(next, {
      id: `model-request-${event.eventId}`,
      type: 'modelRequest', status: 'running', startedAt: timestamp,
      collapsed: true, manuallyControlled: false, content: '', value: data,
    });
  }

  if (kind === 'final_response_tool_rejected' && event.lifecycle === 'info') {
    return moveAnswerToTimeline(next, timestamp, `assistant-${event.eventId}`);
  }

  if (kind === 'tool_call_update') {
    const callId = event.callId || readString(data.toolCallId);
    const toolCall = findToolCall(next, callId, readString(data.functionName));
    if (toolCall && data.content !== undefined) {
      next = upsertToolResult(next, toolCall, valueToText(data.content), 'running', timestamp, true, data.content, 'process');
    }
  }

  const reasoningText = isThoughtKind(kind)
    ? readString(data.text) || readReasoningPayload(data)
    : readReasoningPayload(data);
  if (event.lifecycle === 'delta' && reasoningText) {
    next = moveAnswerToTimeline(next, timestamp, `assistant-before-${event.eventId}`);
    next = appendReasoningDelta(next, event, timestamp, reasoningText);
  } else if (event.lifecycle === 'delta' && isThoughtKind(kind)) {
    next = ensureActiveReasoning(next, event, timestamp);
  }

  if (event.lifecycle === 'delta' && Array.isArray(data.toolCallDeltas)) {
    const activeReasoning = [...next.items].reverse().find((item) => item.type === 'reasoning' && item.status === 'running');
    next = finishActiveReasoning(next, timestamp, 'success');
    if (activeReasoning) next.reasoningCompletionItemId = activeReasoning.id;
    next = moveAnswerToTimeline(next, timestamp, `assistant-before-${event.eventId}`);
    const pending = [...next.items].reverse().find((item) => item.type === 'modelRequest' && item.status === 'running');
    if (pending) {
      const value = asObject(pending.value) || {};
      const calls = Array.isArray(value.streamingToolCalls)
        ? value.streamingToolCalls.map((call) => ({ ...asObject(call) })) : [];
      for (const raw of data.toolCallDeltas) {
        const delta = asObject(raw);
        if (!delta || typeof delta.index !== 'number') continue;
        let call = calls.find((entry) => entry.index === delta.index);
        if (!call) { call = { index: delta.index, arguments: '' }; calls.push(call); }
        if (readString(delta.name)) call.name = delta.name;
        if (readString(delta.id)) call.id = delta.id;
        call.arguments = readString(call.arguments) + readString(delta.arguments);
      }
      const updated = { ...pending, value: { ...value, streamingToolCalls: calls } };
      next = { ...next, items: Array.isArray(value.streamingToolCalls)
        ? next.items.map((item) => item.id === pending.id ? updated : item)
        : [...next.items.filter((item) => item.id !== pending.id), updated] };
    }
  }

  if (event.lifecycle === 'delta' && typeof data.text === 'string' && data.text && kind !== 'tool_call' && kind !== 'tool_call_update' && !isThoughtKind(kind)) {
    const activeReasoning = [...next.items].reverse().find((item) =>
      item.type === 'reasoning' && item.status === 'running'
    );
    next.answer += data.text;
    next = finishActiveReasoning(next, timestamp, 'success');
    if (activeReasoning) {
      next.reasoningCompletionItemId = activeReasoning.id;
    }
  }

  if (event.lifecycle === 'completed') {
    if (reasoningText) next = completeReasoningText(next, event, timestamp, reasoningText);
    else next.reasoningCompletionItemId = undefined;
    const responseText = isThoughtKind(kind) ? '' : readString(data.text);
    if (responseText) next = reconcileModelResponse(next, responseText);
    next = finishActiveReasoning(next, timestamp, 'success');
  }

  if (event.lifecycle === 'failed') {
    next = finishActiveReasoning(next, timestamp, 'error');
    next = appendError(next, event, timestamp);
  }

  return next;
}

function isVisibleOutputChunk(data: Record<string, unknown>): boolean {
  const text = readString(data.text);
  const kind = readString(data.kind);
  return Boolean(text) && kind !== 'thought' && kind !== 'reasoning' && kind !== 'tool_call' && kind !== 'tool_call_update';
}

function isThoughtKind(kind: string): boolean {
  return kind === 'thought' || kind === 'reasoning';
}

function readReasoningPayload(data: Record<string, unknown>): string {
  return readString(data.reasoning) ||
    readString(data.reasoningContent) ||
    readString(data.reasoningTokens) ||
    readString(data.reasoning_content) ||
    readString(data.reasoning_tokens);
}

function appendReasoningDelta(
  run: RunTimeline,
  event: HarnessEvent,
  timestamp: string,
  text: string,
): RunTimeline {
  const next = ensureActiveReasoning(run, event, timestamp);
  const active = [...next.items].reverse().find((item) => item.type === 'reasoning' && item.status === 'running');
  if (!active) return next;
  return {
    ...next,
    items: next.items.map((item) => item.id === active.id
      ? { ...item, content: item.content + text }
      : item),
  };
}

function completeReasoningText(
  run: RunTimeline,
  event: HarnessEvent,
  timestamp: string,
  text: string,
): RunTimeline {
  const completionItemId = run.reasoningCompletionItemId;
  if (completionItemId) {
    const completionItem = run.items.find((item) => item.id === completionItemId);
    if (completionItem) {
      return {
        ...run,
        reasoningCompletionItemId: undefined,
        items: run.items.map((item) => item.id === completionItemId
          ? { ...item, content: text, finishedAt: item.finishedAt || timestamp }
          : item),
      };
    }
  }
  const active = [...run.items].reverse().find((item) => item.type === 'reasoning' && item.status === 'running');
  if (!active) return appendReasoningDelta(run, event, timestamp, text);
  if (active.content === text) return run;
  if (text.startsWith(active.content)) {
    return {
      ...run,
      items: run.items.map((item) => item.id === active.id ? { ...item, content: text } : item),
    };
  }
  return appendReasoningDelta(run, event, timestamp, text);
}

function ensureActiveReasoning(run: RunTimeline, event: HarnessEvent, timestamp: string): RunTimeline {
  if (run.items.some((item) => item.type === 'reasoning' && item.status === 'running')) return run;
  return appendItem(run, {
    id: `reasoning-${event.eventId}`,
    type: 'reasoning',
    status: 'running',
    startedAt: timestamp,
    collapsed: false,
    manuallyControlled: false,
    content: '',
  });
}

function finishActiveReasoning(
  run: RunTimeline,
  finishedAt: string,
  status: 'success' | 'error' | 'cancelled',
): RunTimeline {
  return {
    ...run,
    items: run.items.map((item) => item.type === 'reasoning' && item.status === 'running'
      ? {
          ...item,
          status,
          finishedAt,
          collapsed: item.manuallyControlled ? item.collapsed : false,
        }
      : item).filter((item) => !(item.type === 'reasoning' && !item.content.trim() && !item.manuallyControlled)),
  };
}

function isExecutionControlInterruption(data: Record<string, unknown> | string): boolean {
  if (typeof data === 'string') {
    return /(?:harness execution was|the run was) (?:paused|cancelled)|\brun_(?:paused|cancelled)\b/i.test(data);
  }
  const error = asObject(data.error);
  const code = readString(data.code) || readString(error?.code);
  if (code === 'run_paused' || code === 'run_cancelled') return true;
  return [
    readString(data.message),
    readString(data.reason),
    readString(data.error),
    readString(error?.message),
  ].some((message) =>
    /(?:harness execution was|the run was) (?:paused|cancelled)|\brun_(?:paused|cancelled)\b/i.test(message)
  );
}

function reconcileModelResponse(run: RunTimeline, content: string): RunTimeline {
  if (run.modelResponseItemId && run.items.some((item) => item.id === run.modelResponseItemId)) {
    return {
      ...run,
      answer: '',
      items: run.items.map((item) => item.id === run.modelResponseItemId ? { ...item, content } : item),
    };
  }
  return { ...run, answer: content };
}

function moveAnswerToTimeline(run: RunTimeline, timestamp: string, itemId: string): RunTimeline {
  const content = run.answer.trim();
  if (!content) return run;
  return {
    ...run,
    answer: '',
    modelResponseItemId: itemId,
    items: [...run.items, {
      id: itemId,
      type: 'assistantMessage',
      status: 'success',
      startedAt: run.startedAt,
      finishedAt: timestamp,
      collapsed: false,
      manuallyControlled: false,
      content,
    }],
  };
}

function upsertToolCall(run: RunTimeline, patch: {
  id: string;
  callId?: string;
  toolId?: string;
  functionName?: string;
  arguments?: unknown;
  status: RunTimelineItemStatus;
  startedAt: string;
  finishedAt?: string;
}): RunTimeline {
  const current = findToolCall(run, patch.callId, patch.functionName);
  if (current) {
    const update: Partial<RunTimelineItem> = {
      type: 'toolCall',
      status: patch.status,
      startedAt: patch.status === 'running' ? patch.startedAt : current.startedAt,
      ...(patch.finishedAt || current.finishedAt ? { finishedAt: patch.finishedAt || current.finishedAt } : {}),
      ...(patch.callId ? { callId: patch.callId } : {}),
      ...(patch.toolId ? { toolId: patch.toolId } : {}),
      ...(patch.functionName ? { functionName: patch.functionName } : {}),
      ...(patch.arguments !== undefined ? { arguments: patch.arguments } : {}),
    };
    return updateToolCall(run, current.id, update);
  }
  return appendItem(run, {
    id: patch.id,
    type: 'toolCall',
    status: patch.status,
    startedAt: patch.startedAt,
    finishedAt: patch.finishedAt,
    collapsed: true,
    manuallyControlled: false,
    content: '',
    ...(patch.callId ? { callId: patch.callId } : {}),
    ...(patch.toolId ? { toolId: patch.toolId } : {}),
    ...(patch.functionName ? { functionName: patch.functionName } : {}),
    ...(patch.arguments !== undefined ? { arguments: patch.arguments } : {}),
  });
}

function findToolCall(run: RunTimeline, callId?: string, functionName?: string): RunTimelineItem | undefined {
  return [...run.items].reverse().find((item) =>
    item.type === 'toolCall' && (
      (Boolean(callId) && item.callId === callId) ||
      (!callId && Boolean(functionName) && item.functionName === functionName && item.status === 'running')
    ),
  );
}

function scopedActivityCallId(data: Record<string, unknown>, callId?: string | null): string | undefined {
  if (!callId) return undefined;
  const parent = readString(data.subagentCallId);
  return parent ? `${parent}:${callId}` : callId;
}

function updateToolCall(run: RunTimeline, itemId: string, patch: Partial<RunTimelineItem>): RunTimeline {
  return {
    ...run,
    items: run.items.map((item) => item.id === itemId ? { ...item, ...patch } : item),
  };
}

function upsertToolResult(
  run: RunTimeline,
  toolCall: RunTimelineItem,
  content: string,
  status: RunTimelineItemStatus,
  timestamp: string,
  append: boolean,
  value?: unknown,
  variant: 'process' | 'result' = 'result',
): RunTimeline {
  const id = `tool-${variant}-${toolCall.callId || toolCall.id}`;
  const current = run.items.find((item) => item.id === id);
  if (current) {
    return {
      ...run,
      items: run.items.map((item) => item.id === id
        ? {
            ...item,
            content: append ? item.content + content : content,
            status,
            ...(status === 'running' ? {} : { finishedAt: timestamp }),
            ...(value !== undefined ? { value } : {}),
          }
        : item),
    };
  }
  return appendItem(run, {
    id,
    parentId: toolCall.id,
    type: 'toolResult',
    status,
    startedAt: timestamp,
    ...(status === 'running' ? {} : { finishedAt: timestamp }),
    collapsed: true,
    manuallyControlled: false,
    content,
    ...(value !== undefined ? { value } : {}),
  });
}

function updateToolResultStatus(
  run: RunTimeline,
  itemId: string,
  status: RunTimelineItemStatus,
  finishedAt: string,
): RunTimeline {
  return {
    ...run,
    items: run.items.map((item) => item.id === itemId
      ? { ...item, status, finishedAt }
      : item),
  };
}

function appendError(run: RunTimeline, event: HarnessEvent, timestamp: string): RunTimeline {
  const content = errorText(event.data || {});
  if (!content || run.items.some((item) => item.id === `error-${event.eventId}`)) return run;
  // A failed model chunk and its propagated agent error describe one failure.
  const previous = [...run.items].reverse().find((item) => item.type === 'error');
  if (event.type === 'agent.error' && previous &&
      asObject(previous.value)?.eventType === 'agent.chunk' &&
      sameError(previous.content, content)) {
    return { ...run, items: run.items.map((item) => item.id === previous.id
      ? { ...item, content, value: { eventType: event.type } } : item) };
  }
  return appendItem(run, {
    id: `error-${event.eventId}`,
    type: 'error',
    status: 'error',
    startedAt: timestamp,
    finishedAt: timestamp,
    collapsed: false,
    manuallyControlled: false,
    content,
    value: { eventType: event.type },
  });
}

function appendItem(run: RunTimeline, item: RunTimelineItem): RunTimeline {
  return { ...run, items: [...run.items, item] };
}

function errorText(data: Record<string, unknown>): string {
  const error = asObject(data.error);
  const code = readString(data.code) || readString(error?.code);
  const message = readString(data.message) || readString(error?.message) || readString(data.reason) || readString(data.error);
  return [code, message].filter(Boolean).join(': ');
}

function asObject(value: unknown): Record<string, unknown> | undefined {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return undefined;
  return value as Record<string, unknown>;
}

function readString(value: unknown): string {
  if (typeof value === 'string') return value;
  if (typeof value === 'number' || typeof value === 'boolean') return String(value);
  return '';
}

function valueToText(value: unknown): string {
  if (typeof value === 'string') return value;
  if (value === undefined || value === null) return '';
  try {
    return JSON.stringify(value, null, 2);
  } catch {
    return String(value);
  }
}
