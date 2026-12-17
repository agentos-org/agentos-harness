export type SidebarOrder = {
  workspaces: string[];
  threads: Record<string, string[]>;
};

export const SIDEBAR_ORDER_KEY = 'agentos-harness-sidebar-order-v1';
export const threadGroupKey = (workspaceId: string | null) => workspaceId === null ? 'chats' : `workspace:${workspaceId}`;

export function parseSidebarOrder(raw: string | null): SidebarOrder {
  const strings = (value: unknown): string[] => Array.isArray(value)
    ? [...new Set(value.filter((id): id is string => typeof id === 'string'))] : [];
  try {
    const value = JSON.parse(raw || '{}');
    return {
      workspaces: strings(value?.workspaces),
      threads: Object.fromEntries(Object.entries(value?.threads || {}).map(([key, ids]) => [key, strings(ids)])),
    };
  } catch {
    return { workspaces: [], threads: {} };
  }
}

// Keep new entries at the top while preserving the manually arranged entries.
export function applySidebarOrder<T>(items: readonly T[], ids: readonly string[], idOf: (item: T) => string): T[] {
  const positions = new Map(ids.map((id, index) => [id, index]));
  return [...items].sort((a, b) => (positions.get(idOf(a)) ?? -1) - (positions.get(idOf(b)) ?? -1));
}

export function insertSidebarEntry(ids: readonly string[], movedId: string, targetId?: string, after = false): string[] {
  if (movedId === targetId) return [...ids];
  const next = ids.filter((id) => id !== movedId);
  const index = targetId ? next.indexOf(targetId) : -1;
  next.splice(index < 0 ? next.length : index + Number(after), 0, movedId);
  return next;
}
