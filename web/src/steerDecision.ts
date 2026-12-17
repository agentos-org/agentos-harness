import { logSteeringDecision } from './shellBridge.ts';
import type { ChatMessage, QueuedDraft, RunStatus } from './types';
import type { RunTimeline } from './runTimeline';

export interface DispatchDecision {
  decision: 'steer' | 'queue';
  reason: string;
  durationMs: number;
  modelId?: string;
  confidence?: number;
  decisionId?: string;
  contextRevision?: string;
}
export interface SteerDecisionContext {
  newMessage: string;
  messages: ChatMessage[];
  run: RunTimeline;
  queuedDrafts: QueuedDraft[];
  modelId: string;
  contextWindowSize?: number;
}
export interface AutomaticSteerState {
  engine: string;
  permission: string;
  status: RunStatus;
  runId?: string | null;
  threadId?: string;
  modelAvailable: boolean;
  hasImages: boolean;
  editing: boolean;
  blocked: boolean;
}
export function canDecideSteering(state: AutomaticSteerState): boolean {
  return state.engine === 'agentos' && state.permission === 'trust' && state.status === 'running' &&
    Boolean(state.runId && state.threadId) && state.modelAvailable && !state.hasImages && !state.editing && !state.blocked;
}
export function sameSteeringTarget(before: AutomaticSteerState, after: AutomaticSteerState): boolean {
  return canDecideSteering(after) && before.runId === after.runId && before.threadId === after.threadId;
}

/** Model, policy and context packing are owned by the Harness engine. */
export function buildSteerDecisionRequest(context: SteerDecisionContext) {
  if (!context.run.threadId || !context.run.runId || !context.newMessage.trim()) return null;
  return {threadId: context.run.threadId, runId: context.run.runId, newMessage: context.newMessage};
}

export async function decideSteering(context: SteerDecisionContext, options: {
  harnessUrl?: string;
  /** Compatibility for embedding callers; now routes through HarnessKit. */
  gatewayUrl?: string;
  token?: string | null; signal?: AbortSignal; timeoutMs?: number;
}): Promise<DispatchDecision> {
  const started = Date.now();
  const traceId = crypto.randomUUID();
  const log = (entry: Record<string, unknown>) => logSteeringDecision({
    traceId, threadId: context.run.threadId, runId: context.run.runId,
    modelId: context.modelId, ...entry,
  });
  const result = (decision: 'steer' | 'queue', reason: string, confidence?: number): DispatchDecision => {
    const outcome = {decision, reason, confidence, modelId: context.modelId, durationMs: Date.now() - started};
    log({phase: 'outcome', ...outcome});
    return outcome;
  };
  const request = buildSteerDecisionRequest(context);
  if (!request) return result('queue', 'context_unavailable_or_too_large');
  const controller = new AbortController();
  const abort = () => controller.abort();
  options.signal?.addEventListener('abort', abort, {once: true});
  if (options.signal?.aborted) controller.abort();
  const timer = setTimeout(abort, options.timeoutMs ?? 2000);
  try {
    const requestBody = JSON.stringify(request);
    log({phase: 'request', requestBody});
    const url = options.harnessUrl || `${(options.gatewayUrl || '').replace(/\/+$/, '')}/harnesskit/v1/threads/${encodeURIComponent(request.threadId)}/decisions/steering`;
    const response = await fetch(url, {
      method: 'POST', signal: controller.signal,
      headers: {'Content-Type': 'application/json', ...(options.token ? {Authorization: `Bearer ${options.token}`} : {})},
      body: requestBody,
    });
    const responseBody = await response.text();
    log({phase: 'response', status: response.status, responseBody});
    if (!response.ok) return result('queue', 'decision_service_error');
    const body = JSON.parse(responseBody);
    if (controller.signal.aborted) return result('queue', 'decision_cancelled_or_timed_out');
    if ((body?.decision !== 'steer' && body?.decision !== 'queue') || typeof body.reason !== 'string' ||
        (body.confidence !== undefined && (!Number.isFinite(body.confidence) || body.confidence < 0 || body.confidence > 1))) {
      return result('queue', 'invalid_decision');
    }
    // The server resolves the selected model and applies its purpose-specific
    // threshold. Repeating that policy here would diverge from headless Kit.
    return {...result(body.decision, body.reason, body.confidence), modelId: body.modelId,
      ...(typeof body.record?.decisionId === 'string' ? {decisionId: body.record.decisionId} : {}),
      ...(typeof body.record?.contextRevision === 'string' ? {contextRevision: body.record.contextRevision} : {}),
      ...(Number.isFinite(body.durationMs) ? {durationMs: body.durationMs} : {})};
  } catch {
    return result('queue', controller.signal.aborted ? 'decision_cancelled_or_timed_out' : 'decision_service_error');
  } finally {
    clearTimeout(timer); options.signal?.removeEventListener('abort', abort);
  }
}

const steerDecisionDetails: Record<string, readonly [string, string]> = {
  not_running: ['发送时任务不在运行中，未发起判断。', 'The task was not running. No check was made.'],
  review_mode: ['审核模式下由你决定是否 Steer。', 'In Review mode, you choose when to Steer.'],
  edited_draft: ['编辑草稿后由你决定是否 Steer。', 'After editing a draft, you choose whether to Steer.'],
  has_images: ['含图片的消息未发起判断。', 'Messages with images are not checked.'],
  controls_pending: ['有操作正在处理，未发起判断。', 'Another action was pending. No check was made.'],
  model_unavailable: ['没有可用的决策模型，未发起判断。', 'No decision model was available. No check was made.'],
  decision_busy: ['另一条消息正在判断，未提交这条。', 'Another message was being checked. This one was not submitted.'],
  run_context_missing: ['当前任务的信息尚未就绪，未发起判断。', 'Task details were not ready. No check was made.'],
  context_unavailable_or_too_large: ['判断所需的信息不足或过长，消息未提交。', 'The context was missing or too large. The message was not submitted.'],
  independent_task: ['判断结果：这是一项独立任务，适合稍后发送。', 'The check found a separate task and suggested sending it later.'],
  uncertain: ['已判断，但无法确定这条消息是否要改变当前任务。', 'The check could not tell whether this message changes the current task.'],
  decision_service_error: ['尝试提交判断，但服务未返回结果。', 'The check was attempted, but the service returned no decision.'],
  invalid_decision: ['判断服务返回的结果无法使用。', 'The check returned an unusable result.'],
  decision_cancelled_or_timed_out: ['判断已取消或超时。', 'The check was cancelled or timed out.'],
  target_changed: ['判断建议立即发送，但当前任务或权限状态已变化。', 'The check suggested sending now, but the task or permissions changed.'],
  automatic_send_skipped: ['判断建议立即发送，但发送条件已变化。', 'The check suggested sending now, but sending was no longer available.'],
  automatic_send_rejected: ['判断建议立即发送，但当前任务未接受这条消息。', 'The check suggested sending now, but the task did not accept the message.'],
  decision_budget_exhausted: ['本次任务的决策预算已用完，消息已保留在队列。', 'The decision budget was exhausted. The message stays queued.'],
  decision_not_confirmed: ['未能确认判断结果，草稿已保留。', 'The decision could not be confirmed. The draft was kept.'],
};

export function steerDecisionDetail(reason: string, chinese: boolean): string {
  const labels = steerDecisionDetails[reason] ?? steerDecisionDetails.decision_not_confirmed;
  return labels[chinese ? 0 : 1];
}
