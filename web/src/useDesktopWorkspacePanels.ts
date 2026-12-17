import { useEffect, useMemo, useRef, useState } from 'react';
import type { FilePresentation } from './DesktopFileBrowser';
import type { DesktopTerminalSession } from './DesktopTerminalPanel';
import type { DesktopAction } from './desktopActions';
import { desktopError, desktopHome, revealDesktopPath } from './desktopBridge';
import type { HarnessWorkspace } from './types';
import { secureRandomUuid } from './uuid';

export function useDesktopWorkspacePanels({ enabled, threadId, workspaceId, workspaces, closeTrace, reportError }: {
  enabled: boolean;
  threadId?: string;
  workspaceId?: string | null;
  workspaces: HarnessWorkspace[];
  closeTrace: () => void;
  reportError: (message: string) => void;
}) {
  const [home, setHome] = useState('');
  const [filesVisible, setFilesVisible] = useState(false);
  const [terminalVisible, setTerminalVisible] = useState(false);
  const [presentation, setPresentation] = useState<FilePresentation>();
  const [sessions, setSessions] = useState<DesktopTerminalSession[]>([]);
  const [activeId, setActiveId] = useState<string>();
  const [height, setHeight] = useState(() => {
    try {
      const value = Number(localStorage.getItem('harness.desktop.terminal-height'));
      return value >= 140 ? value : 240;
    } catch { return 240; }
  });
  const displayed = useRef(new Set<string>());
  const sessionIdsByAction = useRef(new Map<string, string>());
  const pendingActions = useRef(new Map<string, { action: Extract<DesktopAction, { kind: 'terminal' }>; threadId?: string; scope: string }>());
  const pendingManualTab = useRef(false);
  const startedAt = useRef(Date.now());

  const scope = workspaceId ? `workspace:${workspaceId}` : 'home';
  const workspace = workspaces.find((item) => item.workspaceId === workspaceId);
  const roots = useMemo(() => {
    if (!workspaceId) return home ? [home] : [];
    return Array.from(new Set(workspace?.folderPaths?.length ? workspace.folderPaths : workspace?.rootPath ? [workspace.rootPath] : []));
  }, [workspaceId, workspace, home]);
  const context = useRef({ threadId, enabled, scope, roots });
  context.current = { threadId, enabled, scope, roots };

  useEffect(() => {
    if (!enabled) return;
    let current = true;
    void desktopHome().then((path) => { if (current) setHome(path); }, (error: unknown) => {
      if (current) reportError(desktopError(error));
    });
    return () => { current = false; };
    // Fetch once when the native capability becomes available.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [enabled]);

  useEffect(() => {
    if (!enabled) return;
    try { localStorage.setItem('harness.desktop.terminal-height', String(height)); } catch { /* preferences are optional */ }
  }, [enabled, height]);

  useEffect(() => {
    for (const [id, pending] of pendingActions.current) {
      if (!enabled || pending.threadId !== threadId || pending.scope !== scope) pendingActions.current.delete(id);
      else if (roots.length) {
        pendingActions.current.delete(id);
        void present(pending.action);
      }
    }
    if (enabled && roots.length && pendingManualTab.current) {
      pendingManualTab.current = false;
      addTerminal();
    }
  }, [enabled, threadId, scope, roots]);

  function addTerminal(path = roots[0], action?: Extract<DesktopAction, { kind: 'terminal' }>) {
    if (!path) return;
    const id = secureRandomUuid();
    if (action) sessionIdsByAction.current.set(action.id, id);
    setSessions((current) => [...current, { id, path, draft: action?.command, actionId: action?.id }]);
    setActiveId(id);
    setTerminalVisible(true);
  }

  function closeTerminal(id: string) {
    const index = sessions.findIndex((item) => item.id === id);
    const session = sessions[index];
    if (!session) return;
    if (session.actionId) sessionIdsByAction.current.delete(session.actionId);
    const remaining = sessions.filter((item) => item.id !== id);
    setSessions(remaining);
    if (activeId === id) setActiveId(remaining[Math.min(index, remaining.length - 1)]?.id);
    if (!remaining.length) setTerminalVisible(false);
  }

  function toggleTerminal() {
    if (!sessions.length && !terminalVisible) {
      if (roots.length) addTerminal();
      else { pendingManualTab.current = true; setTerminalVisible(true); }
    } else {
      pendingManualTab.current = false;
      setTerminalVisible((value) => !value);
    }
  }

  function showFiles() {
    closeTrace();
    setFilesVisible(true);
  }

  function toggleFiles() {
    if (filesVisible) setFilesVisible(false);
    else showFiles();
  }

  async function present(action: DesktopAction) {
    const source = context.current;
    if (!source.enabled) return;
    if (action.kind === 'file') {
      setPresentation({ path: action.path, scope: source.scope });
      showFiles();
      return;
    }
    const existing = sessionIdsByAction.current.get(action.id);
    if (existing) {
      setActiveId(existing);
      setTerminalVisible(true);
      return;
    }
    if (!source.roots.length) {
      pendingActions.current.set(action.id, { action, threadId: source.threadId, scope: source.scope });
      setTerminalVisible(true);
      return;
    }
    const stillCurrent = () => context.current.threadId === source.threadId && context.current.scope === source.scope && context.current.enabled;
    try {
      const location = await revealDesktopPath(action.directory || '.', source.roots);
      if (!stillCurrent()) return;
      if (!location.directory) throw new Error('The terminal location must be a directory');
      const existing = sessionIdsByAction.current.get(action.id);
      if (existing) { setActiveId(existing); setTerminalVisible(true); }
      else addTerminal(location.path, action);
    } catch (error) {
      if (stillCurrent()) reportError(desktopError(error));
    }
  }

  function presentLive(action: DesktopAction) {
    if (!context.current.enabled || !(Date.parse(action.timestamp) >= startedAt.current) || displayed.current.has(action.id)) return;
    displayed.current.add(action.id);
    void present(action);
  }

  return {
    scope, roots, filesVisible, terminalVisible, presentation, sessions, activeId, height,
    toggleFiles, hideFiles: () => setFilesVisible(false), toggleTerminal,
    hideTerminal: () => { pendingManualTab.current = false; setTerminalVisible(false); },
    addTerminal: () => addTerminal(), closeTerminal, setActiveId, present, presentLive,
    clearDraft: (id: string) => setSessions((current) => current.map((item) => item.id === id ? { ...item, draft: undefined } : item)),
    resize: (size: number) => setHeight(Math.max(140, Math.min(size, Math.round(window.innerHeight * 0.55)))),
  };
}
