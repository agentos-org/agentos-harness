import type { ChatMessage, HarnessThreadSnapshot } from './types';

/** Discard cached messages explicitly removed by an edited resend. */
export function withoutSupersededTurnMessages(
  messages: ChatMessage[],
  snapshot: Pick<HarnessThreadSnapshot, 'supersededTurnIds' | 'runSummaries'>,
): ChatMessage[] {
  const turns = new Set(snapshot.supersededTurnIds ?? []);
  if (!turns.size) return messages;
  const runs = new Set((snapshot.runSummaries ?? [])
    .filter((run) => run.turnId && turns.has(run.turnId))
    .map((run) => run.runId));
  return messages.filter((message) =>
    !(message.turnId && turns.has(message.turnId)) &&
    !(message.runId && runs.has(message.runId)) &&
    !(message.outcome?.runId && runs.has(message.outcome.runId)),
  );
}
