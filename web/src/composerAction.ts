import type { RunStatus } from './types';

export type ComposerAction = 'send' | 'enqueue' | 'pause' | 'stop' | 'resume';

export function hasComposerContent(text: string, imageCount: number): boolean {
  return text.trim().length > 0 || imageCount > 0;
}

export function resolveComposerAction(status: RunStatus, hasContent: boolean): ComposerAction {
  const hasUnfinishedRun = status === 'queued' || status === 'running' || status === 'waitingForApproval' || status === 'paused';
  if (hasContent) return hasUnfinishedRun && status !== 'paused' ? 'enqueue' : 'send';
  if (status === 'paused') return 'resume';
  // A queued instruction has no executing Run to pause yet.
  if (status === 'queued') return 'stop';
  if (hasUnfinishedRun) return 'pause';
  return 'send';
}


export function resolveComposerIcon(
  action: ComposerAction,
  pendingControl: 'pause_run' | 'resume_run' | 'stop_turn' | null,
): 'play' | 'square' | 'send' | 'pending' {
  if (pendingControl) return 'pending';
  if (action === 'resume') return 'play';
  if (action === 'pause' || action === 'stop') return 'square';
  return 'send';
}

/** A draft can redirect an executing Run or supply the next instruction to a paused Run. */
export function canSteerDraft(status: RunStatus): boolean {
  return status === 'running' || status === 'paused' || status === 'waitingForApproval';
}
