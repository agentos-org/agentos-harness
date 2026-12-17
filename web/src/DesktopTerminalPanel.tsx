import { Channel, invoke } from '@tauri-apps/api/core';
import { FitAddon } from '@xterm/addon-fit';
import { Terminal } from '@xterm/xterm';
import '@xterm/xterm/css/xterm.css';
import { ChevronDown, Play, Plus, Terminal as TerminalIcon, X } from 'lucide-react';
import { useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent, type PointerEvent } from 'react';
import { desktopError, desktopPathName } from './desktopBridge';
import { secureRandomUuid } from './uuid';

export type DesktopTerminalSession = { id: string; path: string; draft?: string; actionId?: string };

interface Props {
  sessions: DesktopTerminalSession[];
  activeId: string | undefined;
  visible: boolean;
  locale: 'zh' | 'en';
  height: number;
  canAdd: boolean;
  onAdd: () => void;
  onChange: (id: string) => void;
  onClose: (id: string) => void;
  onHide: () => void;
  onClearDraft: (id: string) => void;
  onResize: (height: number) => void;
}

export default function DesktopTerminalPanel({ sessions, activeId, visible, locale, height, canAdd, onAdd, onChange, onClose, onHide, onClearDraft, onResize }: Props) {
  const label = locale === 'zh' ? '终端' : 'Terminal';
  const addLabel = locale === 'zh' ? '新建终端标签' : 'New terminal tab';
  const hideLabel = locale === 'zh' ? '收起终端' : 'Hide terminal';
  const resizeLabel = locale === 'zh' ? '调整终端高度' : 'Resize terminal';
  const tabList = useRef<HTMLDivElement>(null);

  function resize(event: PointerEvent<HTMLDivElement>) {
    if (event.button !== 0) return;
    event.preventDefault();
    event.currentTarget.setPointerCapture(event.pointerId);
  }

  function tabKeys(event: KeyboardEvent<HTMLDivElement>) {
    if (event.target instanceof HTMLElement && event.target.getAttribute('role') !== 'tab') return;
    const at = sessions.findIndex((session) => session.id === activeId);
    const next = event.key === 'Home' ? 0 : event.key === 'End' ? sessions.length - 1
      : event.key === 'ArrowLeft' ? (at - 1 + sessions.length) % sessions.length
      : event.key === 'ArrowRight' ? (at + 1) % sessions.length : -1;
    if (next < 0 || !sessions[next]) return;
    event.preventDefault();
    onChange(sessions[next].id);
    tabList.current?.querySelectorAll<HTMLButtonElement>('[role="tab"]')[next]?.focus();
  }

  return <section hidden={!visible} className="desktop-terminal" aria-label={label} style={{ height }}>
    <div role="separator" aria-orientation="horizontal" aria-label={resizeLabel} tabIndex={0} className="desktop-terminal-splitter"
      onPointerDown={resize} onPointerMove={(event) => {
        if (event.currentTarget.hasPointerCapture(event.pointerId)) onResize(window.innerHeight - event.clientY);
      }} onKeyDown={(event) => {
        if (event.key === 'ArrowUp' || event.key === 'ArrowDown') {
          event.preventDefault();
          onResize(height + (event.key === 'ArrowUp' ? 20 : -20));
        }
      }} />
    <div className="desktop-terminal-header">
      <div className="desktop-terminal-tabstrip">
        <div ref={tabList} className="desktop-terminal-tabs" role="tablist" aria-label={label} onKeyDown={tabKeys}>
          {sessions.map((session, index) => {
            const name = desktopPathName(session.path);
            const number = sessions.slice(0, index).filter((item) => item.path === session.path).length + 1;
            const tab = number > 1 ? `${name} ${number}` : name;
            const closeLabel = locale === 'zh' ? `关闭 ${tab}` : `Close ${tab}`;
            return <div className="desktop-terminal-tab" key={session.id} data-active={session.id === activeId}>
              <button type="button" role="tab" id={`terminal-tab-${session.id}`} aria-selected={session.id === activeId} aria-controls={`terminal-panel-${session.id}`} tabIndex={session.id === activeId ? 0 : -1} onClick={() => onChange(session.id)} title={session.path}><TerminalIcon size={14} /><span>{tab}</span></button>
              <button type="button" className="desktop-icon" aria-label={closeLabel} title={closeLabel} onClick={() => onClose(session.id)}><X size={12} /></button>
            </div>;
          })}
        </div>
        <button type="button" className="desktop-icon" disabled={!canAdd} aria-label={addLabel} title={addLabel} onClick={onAdd}><Plus size={16} /></button>
      </div>
      <button type="button" className="desktop-icon" aria-label={hideLabel} title={hideLabel} onClick={onHide}><ChevronDown size={17} /></button>
    </div>
    {sessions.map((session) => <TerminalSession key={session.id} session={session} active={visible && session.id === activeId} locale={locale} onClearDraft={onClearDraft} />)}
  </section>;
}

function readTerminalTheme(root: HTMLElement) {
  const css = getComputedStyle(root);
  const foreground = css.getPropertyValue('--text').trim();
  return {
    background: css.getPropertyValue('--terminal-surface').trim(),
    foreground,
    cursor: foreground,
    selectionBackground: css.getPropertyValue('--border-strong').trim(),
  };
}

function TerminalSession({ session, active, locale, onClearDraft }: { session: DesktopTerminalSession; active: boolean; locale: 'zh' | 'en'; onClearDraft: (id: string) => void }) {
  const surface = useRef<HTMLDivElement>(null);
  const terminal = useRef<Terminal>(null);
  const fit = useRef<FitAddon>(null);
  const nativeId = useRef<string>(null);
  const [status, setStatus] = useState<'starting' | 'ready' | 'closed'>('starting');
  const [error, setError] = useState('');
  const [draft, setDraft] = useState(session.draft ?? '');
  const sending = useRef(false);
  const [runningDraft, setRunningDraft] = useState(false);
  const hasDraft = session.draft !== undefined;

  useEffect(() => {
    const element = surface.current;
    if (!element) return;
    const root = element.ownerDocument.documentElement;
    let disposed = false;
    let ended = false;
    const id = secureRandomUuid();
    const xterm = new Terminal({
      fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace',
      fontSize: 12,
      cursorBlink: true,
      scrollback: 6000,
      theme: readTerminalTheme(root),
    });
    const fitAddon = new FitAddon();
    xterm.loadAddon(fitAddon);
    xterm.open(element);
    terminal.current = xterm;
    fit.current = fitAddon;
    nativeId.current = id;
    const themeObserver = new MutationObserver(() => {
      xterm.options.theme = readTerminalTheme(root);
    });
    themeObserver.observe(root, { attributeFilter: ['data-theme'] });
    if (element.clientWidth && element.clientHeight) fitAddon.fit();
    const output = new Channel<number[] | null>();
    output.onmessage = (data) => {
      if (disposed) return;
      if (data === null) {
        ended = true;
        setStatus('closed');
      } else xterm.write(new Uint8Array(data));
    };
    const started = invoke('desktop_terminal_start', { id, path: session.path, cols: xterm.cols, rows: xterm.rows, output });
    void started.then(() => {
      if (!disposed && !ended) {
        setStatus('ready');
        void invoke('desktop_terminal_resize', { id, cols: xterm.cols, rows: xterm.rows }).catch(() => {});
      }
    }, (cause: unknown) => {
      if (!disposed) { setError(desktopError(cause)); setStatus('closed'); }
    });
    let writes = Promise.resolve();
    const input = xterm.onData((data) => {
      if (ended || xterm.options.disableStdin) return;
      writes = writes.then(async () => {
        await started;
        if (!disposed && !ended) await invoke('desktop_terminal_write', { id, data });
      }).catch((cause: unknown) => { if (!disposed && !ended) setError(desktopError(cause)); });
    });
    const resized = xterm.onResize(({ cols, rows }) => {
      void started.then(() => {
        if (!disposed && !ended) return invoke('desktop_terminal_resize', { id, cols, rows });
      }).catch(() => {});
    });
    const sizeObserver = new ResizeObserver(() => { if (element.clientWidth && element.clientHeight) fitAddon.fit(); });
    sizeObserver.observe(element);
    return () => {
      disposed = true;
      sizeObserver.disconnect();
      themeObserver.disconnect();
      input.dispose();
      resized.dispose();
      xterm.dispose();
      void started.then(() => invoke('desktop_terminal_close', { id })).catch(() => {});
    };
  }, [session.path]);

  useLayoutEffect(() => {
    const xterm = terminal.current;
    if (!active || !xterm || !surface.current?.clientHeight) return;
    fit.current?.fit();
    xterm.refresh(0, xterm.rows - 1);
  }, [active]);

  useEffect(() => {
    if (terminal.current) terminal.current.options.disableStdin = hasDraft || status !== 'ready';
  }, [hasDraft, status]);

  async function runDraft() {
    const id = nativeId.current;
    if (!id || status !== 'ready' || sending.current || !draft.trim()) return;
    sending.current = true;
    setRunningDraft(true);
    try {
      // The model result stays in a text field until the user submits it here.
      const command = draft.replace(/\r\n|\r/g, '\n');
      if (/[\x00-\x08\x0b-\x1f\x7f]/.test(command)) {
        throw new Error(locale === 'zh' ? '命令包含不可见控制字符。' : 'The command contains non-printing control characters.');
      }
      const text = command.replace(/\n/g, '\r');
      const input = terminal.current?.modes.bracketedPasteMode ? `\x1b[200~${text}\x1b[201~` : text;
      setError('');
      await invoke('desktop_terminal_write', { id, data: `${input}\r` });
      onClearDraft(session.id);
      terminal.current?.focus();
    } catch (cause) { setError(desktopError(cause)); }
    finally { sending.current = false; setRunningDraft(false); }
  }

  const stopped = locale === 'zh' ? '终端进程已退出' : 'Terminal process exited';
  const runLabel = locale === 'zh' ? '运行' : 'Run';
  const draftLabel = locale === 'zh' ? '待执行命令' : 'Command draft';
  return <div id={`terminal-panel-${session.id}`} role="tabpanel" aria-labelledby={`terminal-tab-${session.id}`} hidden={!active} className="desktop-terminal-session">
    <code className="desktop-terminal-path" title={session.path}>{session.path}</code>
    {hasDraft && <form className="desktop-terminal-draft" onSubmit={(event) => { event.preventDefault(); void runDraft(); }}>
      <label><span>{draftLabel}</span>
        <textarea aria-label={draftLabel} value={draft} onChange={(event) => setDraft(event.target.value)} rows={draft.includes('\n') ? 2 : 1} spellCheck={false} onKeyDown={(event) => {
          if (event.key === 'Enter' && (event.metaKey || event.ctrlKey) && !event.nativeEvent.isComposing) {
            event.preventDefault();
            void runDraft();
          }
        }} />
      </label>
      <button type="submit" className="desktop-secondary" disabled={status !== 'ready' || runningDraft || !draft.trim()}><Play size={13} />{runLabel}</button>
      <button type="button" className="desktop-icon" disabled={runningDraft} aria-label={locale === 'zh' ? '丢弃草稿' : 'Discard draft'} title={locale === 'zh' ? '丢弃草稿' : 'Discard draft'} onClick={() => onClearDraft(session.id)}><X size={15} /></button>
    </form>}
    <div className="desktop-terminal-surface" ref={surface} />
    {error ? <p className="desktop-panel-error" role="alert">{error}</p> : status === 'closed' && <p className="desktop-terminal-status" role="status">{stopped}</p>}
  </div>;
}
