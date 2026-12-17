import { ChevronDown, Check } from 'lucide-react';
import { useEffect, useId, useRef, useState } from 'react';

export type VisionModelOption = {
  value: string;
  label: string;
  disabled?: boolean;
  modelName?: string;
  capabilities?: string[];
  inputSummary?: string;
  outputSummary?: string;
  contextWindowSize?: number;
};

/** Opens below the trigger instead of macOS select's covering popup. */
export function VisionModelSelect({ value, options, label, onChange, disabled = false }: {
  value: string;
  options: VisionModelOption[];
  label: string;
  disabled?: boolean;
  onChange: (value: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const root = useRef<HTMLDivElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const menuId = useId();
  const selected = options.find((option) => option.value === value);
  useEffect(() => {
    if (!open) return;
    const outside = (event: PointerEvent) => {
      if (event.target instanceof Node && !root.current?.contains(event.target)) setOpen(false);
    };
    document.addEventListener('pointerdown', outside);
    return () => document.removeEventListener('pointerdown', outside);
  }, [open]);
  const focusOption = (last = false) => requestAnimationFrame(() => {
    const buttons = root.current?.querySelectorAll<HTMLButtonElement>('[role="option"]:not(:disabled)');
    if (buttons?.length) buttons[last ? buttons.length - 1 : 0].focus();
  });
  return (
    <div className="vision-model-select relative mt-5" ref={root} onKeyDown={(event) => {
      if (event.key === 'Escape') { setOpen(false); trigger.current?.focus(); event.stopPropagation(); }
      if (event.key === 'Tab') setOpen(false);
      if (!open || !['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) return;
      event.preventDefault();
      const buttons = Array.from(root.current!.querySelectorAll<HTMLButtonElement>('[role="option"]:not(:disabled)'));
      if (!buttons.length) return;
      const index = buttons.indexOf(document.activeElement as HTMLButtonElement);
      const next = event.key === 'Home' ? 0 : event.key === 'End' ? buttons.length - 1
        : index < 0 ? (event.key === 'ArrowUp' ? buttons.length - 1 : 0)
        : event.key === 'ArrowDown' ? (index + 1) % buttons.length : (index - 1 + buttons.length) % buttons.length;
      buttons[next].focus();
    }}>
      <button ref={trigger} type="button" disabled={disabled} aria-label={label} aria-haspopup="listbox" aria-expanded={open} aria-controls={menuId}
        className="vision-model-trigger flex w-full items-center justify-between gap-3 rounded-lg border border-white/[0.08] bg-white/[0.04] px-3 py-2.5 text-left text-xs text-slate-300"
        onClick={() => setOpen((current) => !current)} onKeyDown={(event) => {
          if (!open && ['ArrowDown', 'ArrowUp'].includes(event.key)) {
            event.preventDefault(); event.stopPropagation(); setOpen(true); focusOption(event.key === 'ArrowUp');
          }
        }}>
        <span className="truncate">{selected?.label ?? label}</span><ChevronDown size={14} className="shrink-0" />
      </button>
      {open && !disabled && <div id={menuId} role="listbox" aria-label={label}
        className="vision-model-options absolute left-0 right-0 top-full z-50 mt-2 max-h-64 overflow-y-auto rounded-lg border border-white/[0.1] bg-[var(--surface-raised)] p-1 shadow-lg">
        {options.map((option, index) => <button key={option.value} type="button" role="option" aria-selected={option.value === value}
          disabled={option.disabled} tabIndex={-1}
          className={`vision-model-option flex w-full items-center justify-between gap-3 rounded-md px-3 py-2.5 text-left text-xs text-slate-300 hover:bg-white/[0.06] focus-visible:bg-white/[0.06] focus-visible:outline-none disabled:opacity-50 ${index === options.length - 1 ? 'mt-1 border-t border-white/[0.08]' : ''}`}
          onClick={() => { onChange(option.value); setOpen(false); trigger.current?.focus(); }}>
          <span className="min-w-0 flex-1">
            <span className="flex min-w-0 items-baseline gap-2">
              <span className="truncate font-medium text-slate-200">{option.label}</span>
              {option.modelName && <span className="truncate text-[10px] text-slate-500">{option.modelName}</span>}
            </span>
            {(option.capabilities?.length || option.inputSummary || option.outputSummary) && (
              <span className="mt-1.5 flex flex-wrap gap-1 text-[9px] text-slate-500">
                {option.capabilities?.map((capability) => <span key={capability} className="rounded bg-white/[0.05] px-1.5 py-0.5">{capability}</span>)}
                {option.inputSummary && <span className="rounded bg-white/[0.05] px-1.5 py-0.5">{option.inputSummary}</span>}
                {option.outputSummary && <span className="rounded bg-white/[0.05] px-1.5 py-0.5">{option.outputSummary}</span>}
              </span>
            )}
          </span>
          <span className="flex shrink-0 items-center gap-2">
            {option.contextWindowSize && <span className="whitespace-nowrap text-[10px] text-slate-500">{option.contextWindowSize.toLocaleString()} ctx</span>}
            {option.value === value && <Check size={13} className="shrink-0" />}
          </span>
        </button>)}
      </div>}
    </div>
  );
}
