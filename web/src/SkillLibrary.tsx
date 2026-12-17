import { BookOpen, FolderInput, LoaderCircle, RefreshCw } from 'lucide-react';
import { useEffect, useLayoutEffect, useRef, useState, useId, type KeyboardEvent } from 'react';
import { cloudAgentOSGateway, listSkills, skillLibrarySettings } from './api';
import { mentionedSkillIds, removeSkillMention, type SkillInfo, type SkillLibrarySettings } from './skills';
import { pickWorkspaceDirectory } from './shellBridge';

export function SkillLibraryPanel({token, zh}: {token: string; zh: boolean}) {
  const [library, setLibrary] = useState<SkillLibrarySettings>();
  const [busy, setBusy] = useState(false);
  const [importing, setImporting] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState('');

  const refresh = async () => {
    setBusy(true);
    setRefreshing(true);
    setError('');
    try {
      setLibrary(await skillLibrarySettings(token));
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setBusy(false);
      setRefreshing(false);
    }
  };
  useEffect(() => { void refresh(); }, [token]);

  const persist = async (next: SkillLibrarySettings) => {
    setLibrary(await skillLibrarySettings(token, next, library));
    window.dispatchEvent(new Event('harness-skills-changed'));
  };
  const save = async (next: SkillLibrarySettings) => {
    setBusy(true);
    setError('');
    try {
      await persist(next);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setBusy(false);
    }
  };
  const importDirectory = async () => {
    if (!library || busy) return;
    setBusy(true);
    setImporting(true);
    setError('');
    try {
      const directory = (await pickWorkspaceDirectory())?.trim();
      if (directory) {
        await persist({...library, roots: [...new Set([...library.roots, directory])]});
      }
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setImporting(false);
      setBusy(false);
    }
  };

  return <div className="space-y-4">
    <div className="flex items-start justify-between gap-4">
      <div className="flex items-center gap-3">
        <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-cyan-300/10 text-cyan-200"><BookOpen size={19} aria-hidden="true" /></div>
        <h3 className="text-sm font-semibold">{zh ? '技能' : 'Skills'}</h3>
      </div>
      <div className="flex shrink-0 items-center gap-2">
        {!cloudAgentOSGateway && <button type="button" className="button-secondary settings-refresh-button" disabled={busy || !library} aria-busy={importing}
          aria-label={importing ? (zh ? '导入中…' : 'Importing…') : (zh ? '导入技能' : 'Import skills')}
          title={zh ? '导入技能' : 'Import skills'} onClick={() => void importDirectory()}>
          {importing ? <LoaderCircle size={15} className="animate-spin" aria-hidden="true" /> : <FolderInput size={15} aria-hidden="true" />}
        </button>}
        <button type="button" className="button-secondary settings-refresh-button" disabled={busy} aria-busy={refreshing}
          aria-label={zh ? '刷新技能目录' : 'Refresh skills'} title={zh ? '刷新技能目录' : 'Refresh skills'} onClick={() => void refresh()}>
          <RefreshCw size={15} className={refreshing ? 'animate-spin' : undefined} aria-hidden="true" />
        </button>
      </div>
    </div>
    <p className="text-xs text-slate-400">{cloudAgentOSGateway
      ? (zh ? '三个 Harness 共用此账号的技能设置。输入 $ 可指定已启用的技能。' : 'Your skill settings apply across all three Harness engines. Type $ to select an enabled skill.')
      : zh ? '已预置通用技能，可直接使用。也可导入含 SKILL.md 的本地目录。三个 Harness 共用技能库；输入 $ 可指定技能。' : 'Built-in skills are ready to use. You can also import local directories containing SKILL.md. All three backends share this library. Type $ to select a skill.'}</p>
    {error && <p role="alert" className="text-xs text-red-300">{error}</p>}
    {library?.catalogError && <p role="alert" className="text-xs text-red-300">{library.catalogError}</p>}
    {!!library?.unavailableRoots?.length && <p role="status" className="text-xs text-amber-300">{zh ? '目录不可用：' : 'Unavailable directories: '}{library.unavailableRoots.join(', ')}</p>}
    {library && <>
      <label className="flex items-center justify-between gap-4 text-xs">
        <span>{zh ? '根据任务自动匹配技能' : 'Match skills automatically'}</span>
        <input
          type="checkbox"
          role="switch"
          className="settings-switch shrink-0"
          aria-label={zh ? '根据任务自动匹配技能' : 'Match skills automatically'}
          checked={library.automatic}
          disabled={busy}
          onChange={(event) => void save({...library, automatic: event.target.checked})}
        />
      </label>
      <p className="text-xs text-slate-500">{zh ? '启用的技能可向模型提供操作指令；工具调用仍遵循当前权限。' : 'Enabled skills provide instructions to the model. Tool calls follow the current permission policy.'}</p>
      {!cloudAgentOSGateway && library.roots.map((root) => <div key={root} className="flex items-center gap-2 text-xs">
        <code className="min-w-0 flex-1 break-all">{root}</code>
        <button type="button" className="button-secondary" disabled={busy} onClick={() => void save({...library, roots: library.roots.filter((value) => value !== root)})}>{zh ? '移除' : 'Remove'}</button>
      </div>)}
      {!library.skills.length && <p className="text-xs text-slate-500">{cloudAgentOSGateway
        ? (zh ? '没有可用的内置技能。' : 'No built-in skills are available.')
        : (zh ? '尚未发现技能。请选择技能文件夹或其父目录。' : 'No skills found. Import a skill folder or its parent directory.')}</p>}
      {library.skills.map((skill) => <div key={`${skill.skillId}@${skill.version}`} className="flex items-center justify-between gap-4 rounded-lg border border-white/10 p-3">
        <div className="min-w-0 flex-1">
          <div className="flex flex-wrap items-center gap-2 text-sm">
            <span>{skill.name}</span>
            {skill.builtin && <span className="rounded bg-cyan-300/10 px-1.5 py-0.5 text-xs text-cyan-200">{zh ? '内置' : 'Built-in'}</span>}
            <span className="text-xs text-slate-500">{skill.version}</span>
          </div>
          <p className="mt-2 text-xs text-slate-400">{skill.description}</p>
          <p className="mt-1 break-all text-xs text-slate-500">${skill.skillId}{skill.source && ` · ${skill.source}`}</p>
          {!!skill.missingToolIds?.length && <p role="status" className="mt-1 text-xs text-amber-300">{zh ? '工具未就绪，请在工具设置中检查：' : 'Tools not ready; check tool settings: '}{skill.missingToolIds.join(', ')}</p>}
          {!!skill.requiredToolIds?.length && <p className="mt-1 text-xs text-slate-400">{zh ? '所需工具：' : 'Required tools: '}{skill.requiredToolIds.join(', ')}</p>}
        </div>
        <input
          type="checkbox"
          role="switch"
          className="settings-switch shrink-0"
          aria-label={zh ? `启用技能 ${skill.name}` : `Enable skill ${skill.name}`}
          checked={!library.disabledSkillIds.includes(skill.skillId)}
          disabled={busy}
          onChange={(event) => void save({...library, disabledSkillIds: event.target.checked
            ? library.disabledSkillIds.filter((id) => id !== skill.skillId)
            : [...library.disabledSkillIds, skill.skillId]})}
        />
      </div>)}
    </>}
  </div>;
}

export function useSkillPicker(value: string, onChange: (value: string) => void, token: string, zh: boolean) {
  const listId = useId();
  const listRef = useRef<HTMLDivElement>(null);
  const [skills, setSkills] = useState<SkillInfo[]>([]);
  const [selected, setSelected] = useState(0);
  const [dismissed, setDismissed] = useState<string>();
  const [error, setError] = useState('');
  useEffect(() => {
    let alive = true;
    const load = () => { void listSkills(token).then((items) => { if (alive) {setSkills(items); setError('');} }).catch((cause) => {if (alive) setError(String(cause));}); };
    load(); window.addEventListener('harness-skills-changed', load);
    return () => {alive = false; window.removeEventListener('harness-skills-changed', load);};
  }, [token]);
  const match = value.match(/(?<![\w$\\])\$([\p{L}\p{N}_.:-]*)$/u);
  const query = match?.[1].toLowerCase();
  const suggestions = query === undefined || dismissed === value ? [] : skills.filter((skill) => [skill.skillId, skill.name, skill.description].some((text) => text.toLowerCase().includes(query)));
  useLayoutEffect(() => {setSelected(0);}, [query]);
  const activeIndex = Math.min(selected, Math.max(0, suggestions.length - 1));
  const activeSkillId = suggestions[activeIndex]?.skillId;
  useLayoutEffect(() => {
    const list = listRef.current;
    const option = list?.querySelector<HTMLElement>('[aria-selected="true"]');
    if (!list || !option) return;
    const listBounds = list.getBoundingClientRect();
    const optionBounds = option.getBoundingClientRect();
    const top = listBounds.top + list.clientTop;
    const bottom = top + list.clientHeight;
    // Scroll only the candidate list; scrollIntoView can also move the chat.
    if (optionBounds.top < top) list.scrollTop -= top - optionBounds.top;
    else if (optionBounds.bottom > bottom) list.scrollTop += optionBounds.bottom - bottom;
  }, [activeIndex, activeSkillId, query]);
  const choose = (skill: SkillInfo) => { onChange(value.replace(/\$[\p{L}\p{N}_.:-]*$/u, `$${skill.skillId} `)); };
  const onKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.nativeEvent.isComposing || !suggestions.length) return false;
    if (event.key === 'Escape') {event.preventDefault(); setDismissed(value); return true;}
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') { event.preventDefault(); setSelected((current) => (Math.min(current, suggestions.length - 1) + (event.key === 'ArrowDown' ? 1 : suggestions.length - 1)) % suggestions.length); return true; }
    if (event.key === 'Tab' || (event.key === 'Enter' && !event.shiftKey)) { event.preventDefault(); choose(suggestions[Math.min(selected, suggestions.length - 1)]); return true; }
    return false;
  };
  const mentioned = mentionedSkillIds(value).filter((id) => skills.some((skill) => skill.skillId === id));
  const view = <>
    {!!mentioned.length && <div className="skill-picker-selected" aria-label={zh ? '指定技能' : 'Selected skills'}>{mentioned.map((id) => <button type="button" key={id} className="skill-picker-chip" onClick={() => onChange(removeSkillMention(value, id))} title={zh ? '移除指定技能' : 'Remove skill'}>${id} ×</button>)}</div>}
    {match && dismissed !== value && <div className="skill-picker-popup">
      {error ? <p role="alert" className="skill-picker-message">{error}</p> : suggestions.length ? (
        <div ref={listRef} id={listId} role="listbox" aria-label={zh ? '选择技能' : 'Choose a skill'} className="skill-picker-list">
          {suggestions.map((skill, index) => <button type="button" tabIndex={-1} key={skill.skillId} id={`${listId}-${index}`} role="option" aria-selected={index === activeIndex} className="skill-picker-option" title={`${skill.name} · $${skill.skillId}\n${skill.description}`} onMouseDown={(event) => event.preventDefault()} onClick={() => choose(skill)}>
            <span className="skill-picker-heading"><strong>{skill.name}</strong><span className="skill-picker-id">${skill.skillId}</span></span>
            <span className="skill-picker-description">{skill.description}</span>
          </button>)}
        </div>
      ) : <p role="status" className="skill-picker-message">{zh ? '没有匹配的技能，可尝试其他名称或在设置中导入。' : 'No matching skills. Try another name or import skills in Settings.'}</p>}
    </div>}
  </>;
  return {view, onKeyDown, onBlur: () => setDismissed(value), onFocus: () => setDismissed(undefined),
    listId: suggestions.length ? listId : undefined, activeId: suggestions.length ? `${listId}-${activeIndex}` : undefined};
}
