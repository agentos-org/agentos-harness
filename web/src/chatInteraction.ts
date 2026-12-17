import type { RunStatus } from './types';

export function queueBlockReason(status: RunStatus, hasImages: boolean, supportsImages: boolean, hasModel: boolean, deliveryError?: string): string | null {
  if (deliveryError) return 'delivery';
  if (!hasModel) return 'model';
  if (hasImages && !supportsImages) return 'images';
  if (status === 'paused') return 'paused';
  if (status === 'failed' || status === 'cancelled') return 'previous';
  if (status !== 'completed' && status !== 'idle') return 'working';
  return null;
}

export function requireAcceptedReceipt(receipt: {status: string; reason?: string | null}): void {
  if (receipt.status !== 'accepted' && receipt.status !== 'queued') {
    throw new Error(receipt.reason || 'The server did not accept this action. Refresh and try again.');
  }
}

export class RejectedDelivery extends Error {}

/** Persist identity before sending; remove only after a run-bearing receipt. */
export async function deliverQueuedDraft<T extends {status: string; runId?: string | null; reason?: string | null}>(
  persist: () => Promise<void>, send: () => Promise<T>, acknowledge: (receipt: T) => void,
): Promise<T> {
  await persist();
  const receipt = await send();
  if (receipt.status === 'rejected' || receipt.status === 'discarded') throw new RejectedDelivery(receipt.reason || 'Submission rejected');
  if (!['accepted', 'queued', 'duplicate'].includes(receipt.status) || !receipt.runId) throw new Error('Submission outcome is unconfirmed; draft retained');
  acknowledge(receipt);
  return receipt;
}
