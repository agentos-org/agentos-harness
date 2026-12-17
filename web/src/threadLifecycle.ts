import type { ComposerDraftSnapshot, ThreadRecord } from './types';

export function isReusableBlankThread(thread: ThreadRecord, draft?: ComposerDraftSnapshot): boolean {
  return !thread.historyPending && !thread.customTitle && thread.messages.length === 0 &&
    !(thread.runSummaries?.length) && !thread.activeRunId && !thread.hasPausedRun &&
    !(thread.queuedCommandCount ?? 0) &&
    !Boolean(draft && (draft.input.trim() || draft.images.length || draft.queuedDrafts.length || draft.editingDraft));
}

export function findBlankThread(threads: ThreadRecord[], selectedId: string, workspaceId: string | null,
  drafts: Record<string, ComposerDraftSnapshot>): ThreadRecord | undefined {
  const eligible = (thread: ThreadRecord) => (thread.workspaceId ?? null) === workspaceId && isReusableBlankThread(thread, drafts[thread.id]);
  return threads.find((thread) => thread.id === selectedId && eligible(thread)) ?? threads.find(eligible);
}

/** Only discard the temporary launch placeholder after real history is available. */
export function removeBootstrapPlaceholder(threads: ThreadRecord[], bootstrapId: string | undefined,
  serverIds: string[], drafts: Record<string, ComposerDraftSnapshot>): ThreadRecord[] {
  if (!serverIds.length) return threads;
  return threads.filter((thread) => thread.id !== bootstrapId || serverIds.includes(thread.id) ||
    !isReusableBlankThread(thread, drafts[thread.id]));
}


type ChatRecency = {
  updatedAt?: string | null;
  chatActivityAt?: string | null;
  id?: string;
  threadId?: string;
};

export function compareChatRecency(a: ChatRecency, b: ChatRecency): number {
  const time = (chat: ChatRecency) => Date.parse(chat.chatActivityAt || chat.updatedAt || '') || 0;
  return time(b) - time(a) || (a.threadId ?? a.id ?? '').localeCompare(b.threadId ?? b.id ?? '');
}

export function selectStartupChat<T extends ChatRecency & {threadId: string}>(
  chats: readonly T[], savedId: string | null,
): string | undefined {
  return chats.find((chat) => chat.threadId === savedId)?.threadId ??
    [...chats].sort(compareChatRecency)[0]?.threadId;
}
