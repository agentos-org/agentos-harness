import type { ChatImageAttachment, ComposerDraftSnapshot, EditingQueuedDraft, QueuedDraft } from './types';

const DATABASE_NAME = 'agentos-harness-composer-drafts';
const DATABASE_VERSION = 1;
const STORE_NAME = 'thread-drafts';

interface StoredComposerDraft {
  threadId: string;
  snapshot: ComposerDraftSnapshot;
  updatedAt: string;
}

let databasePromise: Promise<IDBDatabase> | null = null;

export function emptyComposerDraft(): ComposerDraftSnapshot {
  return { input: '', images: [], queuedDrafts: [], editingDraft: null };
}

function isObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function normalizeImage(value: unknown): ChatImageAttachment | null {
  if (!isObject(value)) return null;
  if (
    typeof value.id !== 'string' ||
    typeof value.name !== 'string' ||
    typeof value.mimeType !== 'string' ||
    typeof value.dataUrl !== 'string'
  ) return null;
  return {
    id: value.id,
    name: value.name,
    mimeType: value.mimeType,
    dataUrl: value.dataUrl,
  };
}

function normalizeQueuedDraft(value: unknown): QueuedDraft | null {
  if (!isObject(value)) return null;
  if (
    typeof value.id !== 'string' ||
    typeof value.content !== 'string' ||
    typeof value.createdAt !== 'string'
  ) return null;
  const images = Array.isArray(value.images)
    ? value.images.map(normalizeImage).filter((image): image is ChatImageAttachment => image !== null)
    : [];
  return {
    id: value.id,
    ...(typeof value.commandId === 'string' ? {commandId: value.commandId} : {}),
    ...(typeof value.manualSteerTargetRunId === 'string' ? {manualSteerTargetRunId: value.manualSteerTargetRunId} : {}),
    ...(typeof value.manualSteerSentAt === 'string' ? {manualSteerSentAt: value.manualSteerSentAt} : {}),
    ...(typeof value.automaticSteerTargetRunId === 'string' ? {automaticSteerTargetRunId: value.automaticSteerTargetRunId} : {}),
    ...(isObject(value.dispatchDecision) && ['steer', 'queue'].includes(String(value.dispatchDecision.decision))
      ? {dispatchDecision: value.dispatchDecision as unknown as import('./steerDecision').DispatchDecision} : {}),
    ...(typeof value.deliveryError === 'string' ? {deliveryError: value.deliveryError} : {}),
    content: value.content,
    createdAt: value.createdAt,
    ...(images.length ? { images } : {}),
  };
}

function normalizeEditingDraft(value: unknown): EditingQueuedDraft | null {
  if (!isObject(value)) return null;
  if (
    typeof value.id !== 'string' ||
    typeof value.createdAt !== 'string' ||
    typeof value.index !== 'number' ||
    !Number.isInteger(value.index) ||
    value.index < 0
  ) return null;
  return { id: value.id, createdAt: value.createdAt, index: value.index,
    originalDraft: normalizeQueuedDraft(value.originalDraft) || undefined,
    previousInput: typeof value.previousInput === 'string' ? value.previousInput : '',
    previousImages: Array.isArray(value.previousImages) ? value.previousImages.map(normalizeImage).filter((image): image is ChatImageAttachment => image !== null) : [],
  };
}

function normalizeSnapshot(value: unknown): ComposerDraftSnapshot | null {
  if (!isObject(value) || typeof value.input !== 'string') return null;
  const images = Array.isArray(value.images)
    ? value.images.map(normalizeImage).filter((image): image is ChatImageAttachment => image !== null)
    : [];
  const queuedDrafts = Array.isArray(value.queuedDrafts)
    ? value.queuedDrafts.map(normalizeQueuedDraft).filter((draft): draft is QueuedDraft => draft !== null)
    : [];
  return {
    input: value.input,
    images,
    queuedDrafts,
    editingDraft: normalizeEditingDraft(value.editingDraft),
  };
}

function openDatabase(): Promise<IDBDatabase> {
  if (databasePromise) return databasePromise;
  const opening = new Promise<IDBDatabase>((resolve, reject) => {
    if (typeof indexedDB === 'undefined') {
      reject(new Error('IndexedDB is unavailable'));
      return;
    }
    const request = indexedDB.open(DATABASE_NAME, DATABASE_VERSION);
    request.onupgradeneeded = () => {
      const database = request.result;
      if (!database.objectStoreNames.contains(STORE_NAME)) {
        database.createObjectStore(STORE_NAME, { keyPath: 'threadId' });
      }
    };
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error || new Error('Could not open composer draft storage'));
    request.onblocked = () => reject(new Error('Composer draft storage upgrade is blocked'));
  }).catch((error: unknown) => {
    databasePromise = null;
    throw error;
  });
  databasePromise = opening;
  return opening;
}

export async function readComposerDrafts(): Promise<Record<string, ComposerDraftSnapshot>> {
  const database = await openDatabase();
  return new Promise((resolve, reject) => {
    const transaction = database.transaction(STORE_NAME, 'readonly');
    const request = transaction.objectStore(STORE_NAME).getAll();
    request.onsuccess = () => {
      const drafts: Record<string, ComposerDraftSnapshot> = {};
      for (const value of request.result as unknown[]) {
        if (!isObject(value) || typeof value.threadId !== 'string') continue;
        const snapshot = normalizeSnapshot(value.snapshot);
        if (snapshot) drafts[value.threadId] = snapshot;
      }
      resolve(drafts);
    };
    request.onerror = () => reject(request.error || new Error('Could not read composer drafts'));
    transaction.onabort = () => reject(transaction.error || new Error('Could not read composer drafts'));
  });
}

function isEmpty(snapshot: ComposerDraftSnapshot): boolean {
  return snapshot.input.length === 0 &&
    snapshot.images.length === 0 &&
    snapshot.queuedDrafts.length === 0 &&
    snapshot.editingDraft === null;
}

export async function writeComposerDraft(
  threadId: string,
  snapshot: ComposerDraftSnapshot,
): Promise<void> {
  const database = await openDatabase();
  await new Promise<void>((resolve, reject) => {
    const transaction = database.transaction(STORE_NAME, 'readwrite');
    const store = transaction.objectStore(STORE_NAME);
    if (isEmpty(snapshot)) {
      store.delete(threadId);
    } else {
      const record: StoredComposerDraft = {
        threadId,
        snapshot,
        updatedAt: new Date().toISOString(),
      };
      store.put(record);
    }
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error || new Error('Could not save composer draft'));
    transaction.onabort = () => reject(transaction.error || new Error('Could not save composer draft'));
  });
}

export async function deleteComposerDraft(threadId: string): Promise<void> {
  const database = await openDatabase();
  await new Promise<void>((resolve, reject) => {
    const transaction = database.transaction(STORE_NAME, 'readwrite');
    transaction.objectStore(STORE_NAME).delete(threadId);
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error || new Error('Could not delete composer draft'));
    transaction.onabort = () => reject(transaction.error || new Error('Could not delete composer draft'));
  });
}
