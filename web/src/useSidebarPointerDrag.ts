import { useEffect, useRef, useState, type MouseEvent, type PointerEvent as ReactPointerEvent, type RefObject } from 'react';

export type SidebarDragSource = { kind: 'thread' | 'workspace'; id: string };
export type SidebarDropTarget =
  | { kind: 'thread'; id: string; workspaceId: string | null; after: boolean }
  | { kind: 'workspace'; id: string; after: boolean }
  | { kind: 'group'; workspaceId: string | null };

type Session = {
  source: SidebarDragSource;
  pointerId: number;
  startX: number;
  startY: number;
  x: number;
  y: number;
  active: boolean;
  element: HTMLElement;
};

function targetAt(root: HTMLElement, x: number, y: number, source: SidebarDragSource): SidebarDropTarget | null {
  const hit = root.ownerDocument.elementFromPoint(x, y);
  if (!hit || !root.contains(hit)) return null;
  if (source.kind === 'workspace') {
    const row = hit.closest<HTMLElement>('[data-sidebar-workspace-row]');
    const id = row?.dataset.sidebarWorkspaceRow;
    if (!row || !id || id === source.id) return null;
    const rect = row.getBoundingClientRect();
    return { kind: 'workspace', id, after: y >= rect.top + rect.height / 2 };
  }
  const group = hit.closest<HTMLElement>('[data-sidebar-workspace-group]');
  const row = hit.closest<HTMLElement>('[data-sidebar-thread-id]');
  const id = row?.dataset.sidebarThreadId;
  if (row && id) {
    if (id === source.id) return null;
    const rect = row.getBoundingClientRect();
    return { kind: 'thread', id, workspaceId: group?.dataset.sidebarWorkspaceGroup ?? null, after: y >= rect.top + rect.height / 2 };
  }
  if (group) return { kind: 'group', workspaceId: group.dataset.sidebarWorkspaceGroup! };
  if (hit.closest('[data-sidebar-chats-group]')) return { kind: 'group', workspaceId: null };
  return null;
}

/** Pointer events work inside WKWebView without a native HTML drag session.
 * A small movement threshold preserves ordinary selection and collapse clicks. */
export function useSidebarPointerDrag(
  rootRef: RefObject<HTMLElement | null>,
  onDrop: (source: SidebarDragSource, target: SidebarDropTarget) => void,
) {
  const session = useRef<Session | null>(null);
  const drop = useRef(onDrop);
  drop.current = onDrop;
  const suppressClickUntil = useRef(0);
  const [source, setSource] = useState<SidebarDragSource | null>(null);
  const [target, setTarget] = useState<SidebarDropTarget | null>(null);

  useEffect(() => {
    let frame = 0;
    const clear = () => {
      const current = session.current;
      session.current = null;
      if (current?.element.hasPointerCapture(current.pointerId)) current.element.releasePointerCapture(current.pointerId);
      cancelAnimationFrame(frame);
      setSource(null);
      setTarget(null);
    };
    const updateTarget = () => {
      const current = session.current, root = rootRef.current;
      if (!current || !root) return;
      const next = targetAt(root, current.x, current.y, current.source);
      setTarget((previous) => JSON.stringify(previous) === JSON.stringify(next) ? previous : next);
    };
    const scroll = () => {
      const current = session.current;
      if (!current?.active) return;
      const area = rootRef.current?.querySelector<HTMLElement>('[data-sidebar-scroll]');
      if (area) {
        const rect = area.getBoundingClientRect();
        if (current.x >= rect.left && current.x <= rect.right && current.y >= rect.top && current.y <= rect.bottom) {
          const delta = current.y < rect.top + 30 ? -10 : current.y > rect.bottom - 30 ? 10 : 0;
          if (delta) { area.scrollTop += delta; updateTarget(); }
        }
      }
      frame = requestAnimationFrame(scroll);
    };
    const move = (event: PointerEvent) => {
      const current = session.current;
      if (!current || current.pointerId !== event.pointerId) return;
      current.x = event.clientX;
      current.y = event.clientY;
      if (!current.active && Math.hypot(current.x - current.startX, current.y - current.startY) < 5) return;
      if (!current.active) {
        current.active = true;
        setSource(current.source);
        try { current.element.setPointerCapture(current.pointerId); } catch { /* Window listeners also cover uncaptured moves. */ }
        frame = requestAnimationFrame(scroll);
      }
      event.preventDefault();
      updateTarget();
    };
    const finish = (event: PointerEvent) => {
      const current = session.current, root = rootRef.current;
      if (!current || current.pointerId !== event.pointerId) return;
      const next = current.active && root ? targetAt(root, event.clientX, event.clientY, current.source) : null;
      if (current.active) suppressClickUntil.current = Date.now() + 500;
      clear();
      if (next) drop.current(current.source, next);
    };
    const cancel = (event: PointerEvent) => { if (session.current?.pointerId === event.pointerId) clear(); };
    const escape = (event: KeyboardEvent) => { if (event.key === 'Escape' && session.current) { suppressClickUntil.current = Date.now() + 500; clear(); } };
    window.addEventListener('pointermove', move, { capture: true, passive: false });
    window.addEventListener('pointerup', finish, true);
    window.addEventListener('pointercancel', cancel, true);
    window.addEventListener('blur', clear);
    window.addEventListener('keydown', escape);
    return () => {
      window.removeEventListener('pointermove', move, true);
      window.removeEventListener('pointerup', finish, true);
      window.removeEventListener('pointercancel', cancel, true);
      window.removeEventListener('blur', clear);
      window.removeEventListener('keydown', escape);
      cancelAnimationFrame(frame);
    };
  }, [rootRef]);

  return {
    source,
    target,
    start(event: ReactPointerEvent<HTMLElement>, item: SidebarDragSource) {
      if (event.button !== 0 || !event.isPrimary) return;
      const button = (event.target as Element).closest('button');
      if (button && !button.hasAttribute('data-sidebar-drag-label')) return;
      session.current = { source: item, pointerId: event.pointerId, startX: event.clientX, startY: event.clientY,
        x: event.clientX, y: event.clientY, active: false, element: event.currentTarget };
      return true;
    },
    suppressClick(event: MouseEvent<HTMLElement>) {
      if (Date.now() < suppressClickUntil.current) {
        event.preventDefault();
        event.stopPropagation();
      }
    },
  };
}
