import { ArrowLeft, ChevronRight, MoreHorizontal, RefreshCw, X } from 'lucide-react';
import { useEffect, useId, useLayoutEffect, useRef, useState, type KeyboardEvent, type MouseEvent } from 'react';
import { createPortal } from 'react-dom';
import { DesktopFileIcon } from './DesktopFileIcon';
import {
  desktopError, desktopPathName, listDesktopFiles, mutateDesktopFiles, openDesktopFile, previewDesktopFile, revealDesktopPath,
  type DesktopDirectory, type DesktopFileEntry, type DesktopFileOperation, type DesktopPreview,
} from './desktopBridge';

type View = { path: string; trail: string[]; selection: string[]; anchor?: string; preview?: string };
type Prompt = { kind: 'file' | 'folder' | 'rename' | 'trash'; paths?: string[]; name: string };
type Copy = { paths: string[]; cut: boolean };

export interface FilePresentation { path: string; scope: string }

interface Props {
  locale: 'zh' | 'en';
  scope: string;
  roots: string[];
  visible: boolean;
  width: number;
  presentation?: FilePresentation;
  onClose: () => void;
}

function formatSize(size: number) {
  if (size < 1024) return `${size} B`;
  if (size < 1024 * 1024) return `${Math.round(size / 1024)} KB`;
  return `${(size / (1024 * 1024)).toFixed(1)} MB`;
}

export function DesktopFileBrowser({ locale, scope, roots, visible, width, presentation, onClose }: Props) {
  const t = (zh: string, en: string) => locale === 'zh' ? zh : en;
  const [views, setViews] = useState<Record<string, View>>({});
  const [listing, setListing] = useState<{ path: string; value?: DesktopDirectory }>();
  const [preview, setPreview] = useState<{ path: string; value: DesktopPreview }>();
  const [refresh, setRefresh] = useState(0);
  const [hidden, setHidden] = useState(false);
  const [clipboard, setClipboard] = useState<Copy>();
  const [canUndo, setCanUndo] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [menu, setMenu] = useState<{ x: number; y: number }>();
  const [prompt, setPrompt] = useState<Prompt>();
  const [focusTarget, setFocusTarget] = useState<'list' | 'preview'>();
  const listRef = useRef<HTMLDivElement>(null);
  const previewRef = useRef<HTMLDivElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);
  const menuTrigger = useRef<HTMLElement | null>(null);
  const operationInProgress = useRef(false);
  const presented = useRef<FilePresentation | undefined>(undefined);
  const id = useId();

  const initial: View = { path: roots[0] || '', trail: [], selection: [] };
  const view = views[scope] || initial;
  const directory = listing?.path === view.path ? listing.value : undefined;
  const entries = directory?.entries || [];
  const selection = entries.filter((entry) => view.selection.includes(entry.path));
  const selected = selection.length === 1 ? selection[0] : undefined;
  const previewData = preview?.path === view.preview ? preview?.value : undefined;
  const listLabel = t('目录内容', 'Directory contents');
  const canBack = !!(view.preview || view.trail.length || directory?.parent);
  const currentEntryIndex = entries.findIndex((entry) => entry.path === view.anchor);

  function update(updateView: (current: View) => View) {
    setViews((current) => ({ ...current, [scope]: updateView(current[scope] || initial) }));
  }

  useEffect(() => {
    if (!visible || !view.path) return;
    let current = true;
    listDesktopFiles(view.path, hidden).then((value) => {
      if (current) setListing({ path: view.path, value });
    }, (cause: unknown) => {
      if (current) {
        setListing({ path: view.path });
        setError(desktopError(cause));
      }
    });
    return () => { current = false; };
  }, [view.path, hidden, refresh, visible]);

  useEffect(() => {
    if (!view.preview || !visible) return;
    const path = view.preview;
    let current = true;
    previewDesktopFile(path).then((value) => {
      if (current) setPreview({ path, value });
    }, (cause: unknown) => { if (current) setError(desktopError(cause)); });
    return () => { current = false; };
  }, [view.preview, visible]);

  useEffect(() => {
    if (!presentation || presentation.scope !== scope || !visible || !roots.length || presented.current === presentation) return;
    let current = true;
    revealDesktopPath(presentation.path, roots, true).then((location) => {
      if (!current) return;
      presented.current = presentation;
      setError('');
      setViews((views) => ({ ...views, [scope]: location.directory
        ? { path: location.path, trail: [], selection: [] }
        : { path: location.parent || roots[0], trail: [], selection: [location.path], anchor: location.path, preview: location.path } }));
    }, (cause: unknown) => {
      if (!current) return;
      presented.current = presentation;
      setError(desktopError(cause));
    });
    return () => { current = false; };
  }, [presentation, scope, roots, visible]);

  useLayoutEffect(() => {
    if (!focusTarget) return;
    if (focusTarget === 'list') {
      const list = listRef.current;
      list?.focus({ preventScroll: true });
      list?.children[currentEntryIndex]?.scrollIntoView({ block: 'nearest' });
    } else {
      previewRef.current?.focus({ preventScroll: true });
    }
    setFocusTarget(undefined);
  }, [focusTarget, currentEntryIndex]);

  useEffect(() => {
    if (!menu) return;
    function dismiss(event: PointerEvent) {
      if (!menuRef.current?.contains(event.target as Node)) setMenu(undefined);
    }
    window.addEventListener('pointerdown', dismiss);
    menuRef.current?.querySelector<HTMLButtonElement>('button:not(:disabled)')?.focus();
    return () => window.removeEventListener('pointerdown', dismiss);
  }, [menu]);

  function navigate(path: string, trail: string[], focus = true, select?: string) {
    setError('');
    setPrompt(undefined);
    setPreview(undefined);
    setMenu(undefined);
    update(() => ({ path, trail, selection: select ? [select] : [], anchor: select }));
    if (focus) setFocusTarget('list');
  }

  function back() {
    if (view.preview) {
      setError('');
      setPreview(undefined);
      update((current) => ({ ...current, preview: undefined }));
      setFocusTarget('list');
    } else if (canBack) {
      const parent = view.trail.at(-1) || directory?.parent;
      if (parent) navigate(parent, view.trail.slice(0, -1), true, view.path);
    }
  }

  function select(entry: DesktopFileEntry, extend = false, toggle = false) {
    update((current) => {
      const anchor = entries.findIndex((item) => item.path === current.anchor);
      if (extend && anchor >= 0) {
        const index = entries.indexOf(entry);
        const range = entries.slice(Math.min(anchor, index), Math.max(anchor, index) + 1).map((item) => item.path);
        return { ...current, selection: toggle ? [...new Set([...current.selection, ...range])] : range };
      }
      const selection = toggle ? (current.selection.includes(entry.path)
        ? current.selection.filter((path) => path !== entry.path) : [...current.selection, entry.path]) : [entry.path];
      return { ...current, selection, anchor: entry.path };
    });
  }

  function open(entry: DesktopFileEntry) {
    if (entry.directory) navigate(entry.path, [...view.trail, view.path]);
    else void openDesktopFile(entry.path).catch((cause: unknown) => setError(desktopError(cause)));
  }

  function showPreview(entry: DesktopFileEntry) {
    if (entry.directory) return;
    setError('');
    setPreview(undefined);
    update((current) => ({ ...current, preview: entry.path }));
    setFocusTarget('preview');
  }

  async function mutate(operation: DesktopFileOperation, pasting?: Copy) {
    if (operationInProgress.current) return;
    operationInProgress.current = true;
    setBusy(true);
    setError('');
    try {
      const result = await mutateDesktopFiles(operation);
      setCanUndo(result.canUndo);
      if (pasting?.cut) setClipboard((current) => current === pasting
        ? (result.failedSources.length ? { paths: result.failedSources, cut: true } : undefined) : current);
      update((current) => {
        if (current.path !== view.path) return current;
        const removed = new Set(operation.action === 'trash' ? result.paths : []);
        const selection = operation.action === 'trash' || operation.action === 'undo'
          ? current.selection.filter((path) => !removed.has(path)) : result.paths;
        return { ...current, selection, anchor: selection[0] };
      });
      if (result.errors.length) setError(result.errors.join('\n'));
      setRefresh((value) => value + 1);
    } catch (cause) {
      setError(desktopError(cause));
    } finally {
      operationInProgress.current = false;
      setBusy(false);
    }
  }

  function paste() {
    if (clipboard && directory) void mutate({ action: clipboard.cut ? 'move' : 'copy', paths: clipboard.paths, directory: directory.path }, clipboard);
  }

  function rename(entry: DesktopFileEntry) { setPrompt({ kind: 'rename', paths: [entry.path], name: entry.name }); }
  function trash(paths: string[]) { if (paths.length) setPrompt({ kind: 'trash', paths, name: '' }); }

  function listKey(event: KeyboardEvent<HTMLDivElement>) {
    if (event.nativeEvent.isComposing || event.altKey) return;
    const mod = event.metaKey || event.ctrlKey;
    const key = event.key.toLowerCase();
    if (mod && ['a', 'c', 'x', 'v', 'z', 'r', '.'].includes(key)) {
      event.preventDefault();
      if (key === 'a') update((current) => ({ ...current, selection: entries.map((entry) => entry.path), anchor: current.anchor || entries[0]?.path }));
      if ((key === 'c' || key === 'x') && selection.length) setClipboard({ paths: selection.map(({ path }) => path), cut: key === 'x' });
      if (key === 'v') paste();
      if (key === 'z' && canUndo) void mutate({ action: 'undo' });
      if (key === 'r') setRefresh((value) => value + 1);
      if (key === '.') setHidden((value) => !value);
      return;
    }
    if (key === 'delete' || (key === 'backspace' && mod)) {
      event.preventDefault();
      trash(selection.map(({ path }) => path));
      return;
    }
    if (mod) return;
    if (['arrowup', 'arrowdown', 'home', 'end'].includes(key) && entries.length) {
      event.preventDefault();
      const next = key === 'home' ? 0 : key === 'end' ? entries.length - 1 : currentEntryIndex + (key === 'arrowup' ? -1 : 1);
      const at = Math.max(0, Math.min(next, entries.length - 1));
      select(entries[at], event.shiftKey);
      listRef.current?.children[at]?.scrollIntoView({ block: 'nearest' });
      return;
    }
    if (key === 'backspace') { event.preventDefault(); back(); }
    if (key === 'f5') { event.preventDefault(); setRefresh((value) => value + 1); }
    if (key === 'escape') update((current) => ({ ...current, selection: [], anchor: undefined }));
    if (!selected) return;
    if (key === 'enter') { event.preventDefault(); open(selected); }
    if (key === ' ') { event.preventDefault(); showPreview(selected); }
    if (key === 'f2') { event.preventDefault(); rename(selected); }
  }

  function openMenu(event: MouseEvent, entry?: DesktopFileEntry) {
    event.preventDefault();
    event.stopPropagation();
    menuTrigger.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    if (entry && !view.selection.includes(entry.path)) select(entry);
    setMenu({ x: Math.max(8, Math.min(event.clientX, window.innerWidth - 225)), y: Math.max(8, Math.min(event.clientY, window.innerHeight - 360)) });
  }

  function menuAction(action: () => void, disabled = false) {
    return { disabled, onClick: () => { setMenu(undefined); listRef.current?.focus(); action(); } };
  }

  const label = t('文件管理器', 'File Manager');
  const shownPath = view.preview || directory?.path || view.path;
  const pathName = !view.preview && scope === 'home' && view.path === roots[0] ? t('用户主目录', 'Home folder') : desktopPathName(shownPath);

  return <aside className="desktop-files desktop-right-pane" hidden={!visible} style={{ width }} aria-label={label}>
    <div className="desktop-panel-heading">
      <strong>{label}</strong>
      <div className="desktop-panel-actions">
        <button type="button" className="desktop-icon" aria-label={t('文件操作', 'File actions')} title={t('文件操作', 'File actions')} aria-haspopup="menu" aria-expanded={!!menu} onClick={(event) => {
          const bounds = event.currentTarget.getBoundingClientRect();
          menuTrigger.current = event.currentTarget;
          setMenu(menu ? undefined : { x: Math.max(8, bounds.right - 215), y: Math.min(bounds.bottom + 4, window.innerHeight - 360) });
        }}><MoreHorizontal size={16} /></button>
        <button type="button" className="desktop-icon" aria-label={t('关闭文件管理器', 'Close File Manager')} title={t('关闭', 'Close')} onClick={onClose}><X size={16} /></button>
      </div>
    </div>
    <div className="desktop-file-location">
      <button type="button" className="desktop-icon" disabled={!canBack} aria-label={t('返回上一层', 'Go back')} title={t('返回上一层', 'Go back')} onClick={back}><ArrowLeft size={16} /></button>
      <div><strong>{pathName}</strong><code title={shownPath}>{shownPath}</code></div>
    </div>
    {roots.length > 1 && !view.preview && <select className="desktop-file-roots" aria-label={t('工作区文件夹', 'Workspace folders')} value="" onChange={(event) => navigate(event.target.value, [])}>
      <option value="" disabled>{t('切换工作区文件夹', 'Switch workspace folder')}</option>
      {roots.map((root) => <option key={root} value={root}>{desktopPathName(root)} · {root}</option>)}
    </select>}
    {view.preview ? <div ref={previewRef} tabIndex={0} className="desktop-preview" onKeyDown={(event) => {
      if (event.altKey || event.metaKey || event.ctrlKey || event.nativeEvent.isComposing) return;
      if (event.key === 'Backspace' || event.key === 'Escape') { event.preventDefault(); back(); }
      if (event.key === 'Enter' && event.target === event.currentTarget) {
        event.preventDefault();
        void openDesktopFile(view.preview!).catch((cause: unknown) => setError(desktopError(cause)));
      }
    }}>
      <div className="desktop-preview-heading"><span>{t('预览', 'Preview')}</span><button type="button" className="desktop-secondary" onClick={() => void openDesktopFile(view.preview!).catch((cause: unknown) => setError(desktopError(cause)))}>{t('打开', 'Open')}</button></div>
      {previewData ? <FilePreview preview={previewData} name={pathName} locale={locale} /> : !error && <p role="status">{t('正在加载预览…', 'Loading preview…')}</p>}
    </div> : <div className="desktop-file-list" role="listbox" aria-label={listLabel} aria-multiselectable="true" aria-activedescendant={currentEntryIndex >= 0 ? `${id}-${currentEntryIndex}` : undefined} tabIndex={0} ref={listRef} onKeyDown={listKey} onContextMenu={openMenu}>
      {entries.map((entry, index) => <div key={entry.path} id={`${id}-${index}`} role="option" aria-selected={view.selection.includes(entry.path)} className="desktop-file-row" title={entry.name} onClick={(event) => {
        select(entry, event.shiftKey, event.metaKey || event.ctrlKey);
        listRef.current?.focus({ preventScroll: true });
      }} onDoubleClick={() => open(entry)} onContextMenu={(event) => openMenu(event, entry)}>
        <DesktopFileIcon name={entry.name} directory={entry.directory} />
        <span className="desktop-file-name">{entry.name}</span>
        {entry.directory ? <ChevronRight className="desktop-file-meta" size={14} aria-hidden="true" /> : <span className="desktop-file-meta">{formatSize(entry.size)}</span>}
      </div>)}
      {!entries.length && !error && <p className="desktop-file-empty" role="status">{directory ? t('空文件夹', 'Empty folder') : t('正在加载目录…', 'Loading directory…')}</p>}
    </div>}
    {error && <p className="desktop-panel-error" role="alert">{error}</p>}
    <div className="desktop-file-footer">
      <span>{view.preview ? t('退格 返回 · 回车 打开', 'Backspace Back · Enter Open') : selection.length > 1 ? t(`已选择 ${selection.length} 项`, `${selection.length} selected`) : selected?.directory ? t('回车 进入 · 退格 返回', 'Enter Open · Backspace Back') : t('空格 预览 · 回车 打开', 'Space Preview · Enter Open')}</span>
      <button type="button" className="desktop-icon" disabled={!!view.preview} onClick={() => { setError(''); setRefresh((value) => value + 1); }} title={t('刷新', 'Refresh')} aria-label={t('刷新', 'Refresh')}><RefreshCw size={13} /></button>
    </div>
    {visible && menu && createPortal(<div ref={menuRef} role="menu" aria-label={t('文件操作', 'File actions')} className="harness-menu desktop-file-menu" style={{ left: menu.x, top: menu.y }} onKeyDown={(event) => {
      if (event.key === 'Escape') { setMenu(undefined); menuTrigger.current?.focus(); }
      if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        event.preventDefault();
        const buttons = [...event.currentTarget.querySelectorAll<HTMLButtonElement>('button:not(:disabled)')];
        const at = buttons.indexOf(document.activeElement as HTMLButtonElement);
        buttons[(at + buttons.length + (event.key === 'ArrowDown' ? 1 : -1)) % buttons.length]?.focus();
      }
    }}>
      {view.preview ? <button type="button" role="menuitem" {...menuAction(() => void openDesktopFile(view.preview!).catch((cause: unknown) => setError(desktopError(cause))))}>{t('打开', 'Open')}</button> : <>
        <button type="button" role="menuitem" {...menuAction(() => { if (selected) open(selected); }, !selected)}>{t('打开', 'Open')}</button>
        <button type="button" role="menuitem" {...menuAction(() => { if (selected) showPreview(selected); }, !selected || selected.directory)}>{t('预览', 'Preview')}</button>
        <button type="button" role="menuitem" {...menuAction(() => setClipboard({ paths: selection.map(({ path }) => path), cut: false }), !selection.length)}>{t('复制', 'Copy')}</button>
        <button type="button" role="menuitem" {...menuAction(() => setClipboard({ paths: selection.map(({ path }) => path), cut: true }), !selection.length)}>{t('剪切', 'Cut')}</button>
        <button type="button" role="menuitem" {...menuAction(paste, !clipboard || busy || !directory)}>{t('粘贴', 'Paste')}</button>
        <button type="button" role="menuitem" {...menuAction(() => { if (selected) rename(selected); }, !selected || busy)}>{t('重命名…', 'Rename…')}</button>
        <button type="button" role="menuitem" {...menuAction(() => setPrompt({ kind: 'folder', name: '' }), !directory || busy)}>{t('新建文件夹…', 'New folder…')}</button>
        <button type="button" role="menuitem" {...menuAction(() => setPrompt({ kind: 'file', name: '' }), !directory || busy)}>{t('新建文件…', 'New file…')}</button>
        <button type="button" role="menuitem" {...menuAction(() => trash(selection.map(({ path }) => path)), !selection.length || busy)}>{t('移到废纸篓…', 'Move to Trash…')}</button>
        <button type="button" role="menuitem" {...menuAction(() => void mutate({ action: 'undo' }), !canUndo || busy)}>{t('撤销', 'Undo')}</button>
        <button type="button" role="menuitemcheckbox" aria-checked={hidden} {...menuAction(() => setHidden((value) => !value))}>{hidden ? t('隐藏的文件已显示', 'Hidden files shown') : t('显示隐藏文件', 'Show hidden files')}</button>
      </>}
    </div>, document.body)}
    {prompt && <form className="desktop-file-prompt" aria-label={t('文件操作', 'File operation')} onKeyDown={(event) => {
      if (event.key === 'Escape') { setPrompt(undefined); setFocusTarget('list'); }
    }} onSubmit={(event) => {
      event.preventDefault();
      if (prompt.kind === 'trash') void mutate({ action: 'trash', paths: prompt.paths || [] });
      else if (prompt.kind === 'rename' && prompt.paths?.[0]) void mutate({ action: 'rename', path: prompt.paths[0], name: prompt.name });
      else if (directory) void mutate({ action: 'create', directory: directory.path, name: prompt.name, folder: prompt.kind === 'folder' });
      setPrompt(undefined);
      setFocusTarget('list');
    }}>
      {prompt.kind === 'trash' ? <p>{t(`将 ${prompt.paths?.length || 0} 项移到废纸篓？`, `Move ${prompt.paths?.length || 0} item(s) to Trash?`)}</p> : <label>
        {prompt.kind === 'rename' ? t('新名称', 'New name') : prompt.kind === 'folder' ? t('文件夹名称', 'Folder name') : t('文件名称', 'File name')}
        <input autoFocus required value={prompt.name} onFocus={(event) => event.target.select()} onChange={(event) => setPrompt({ ...prompt, name: event.target.value })} />
      </label>}
      <div><button type="button" autoFocus={prompt.kind === 'trash'} className="desktop-secondary" onClick={() => { setPrompt(undefined); setFocusTarget('list'); }}>{t('取消', 'Cancel')}</button>
        <button type="submit" className="desktop-secondary" disabled={busy}>{prompt.kind === 'trash' ? t('移到废纸篓', 'Move to Trash') : t('确定', 'OK')}</button></div>
    </form>}
  </aside>;
}

function FilePreview({ preview, name, locale }: { preview: DesktopPreview; name: string; locale: 'zh' | 'en' }) {
  const [media, setMedia] = useState<{ preview: DesktopPreview; url: string }>();
  useEffect(() => {
    if (preview.kind !== 'media') return;
    const data = Uint8Array.from(atob(preview.base64), (value) => value.charCodeAt(0));
    const url = URL.createObjectURL(new Blob([data], { type: preview.mime }));
    setMedia({ preview, url });
    return () => URL.revokeObjectURL(url);
  }, [preview]);
  if (preview.kind === 'text') return <>
    <pre>{preview.content}</pre>{preview.truncated && <p>{locale === 'zh' ? '仅显示文件开头。' : 'Showing the beginning of the file.'}</p>}
  </>;
  if (preview.kind === 'unsupported') return <p>{locale === 'zh' ? '请用默认应用查看此文件。' : 'Open this file in its default app.'} · {formatSize(preview.size)}</p>;
  if (media?.preview !== preview) return null;
  if (preview.mime.startsWith('image/')) return <img src={media.url} alt={name} />;
  if (preview.mime.startsWith('audio/')) return <audio controls src={media.url} aria-label={name} />;
  if (preview.mime.startsWith('video/')) return <video controls src={media.url} aria-label={name} />;
  return <iframe title={name} src={media.url} sandbox="allow-same-origin" />;
}
