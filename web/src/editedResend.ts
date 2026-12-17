import type { ThreadRecord } from './types';

// Release the old run identity before snapshot reconciliation can rebuild its
// timeline under the edited instruction. Audit history stays on the server.
export function prepareEditedResend(
  thread: ThreadRecord,
  messageId: string,
  content: string,
  createdAt: string,
  revision?: number,
): ThreadRecord {
  const index = thread.messages.findIndex((message) => message.id === messageId);
  if (index < 0) return thread;
  const removedMessages = thread.messages.slice(index);
  const removedTurns = new Set(removedMessages.map((message) => message.turnId).filter(Boolean));
  const removedRuns = new Set(removedMessages.flatMap((message) =>
    [message.runId, message.outcome?.runId].filter(Boolean),
  ));
  return {
    ...thread,
    ...(typeof revision === 'number' ? { revision } : {}),
    activeRunId: null,
    hasPausedRun: false,
    runSummaries: thread.runSummaries?.filter((summary) =>
      !removedRuns.has(summary.runId) && !(summary.turnId && removedTurns.has(summary.turnId)),
    ),
    messages: [
      ...thread.messages.slice(0, index),
      {
        ...thread.messages[index],
        content,
        createdAt,
        outcome: undefined,
        runId: undefined,
        turnId: undefined,
      },
    ],
  };
}
