import { AppWindow, Check, ChevronLeft, ChevronRight, ChevronUp, Coins, FileText, Gift, Image as ImageIcon, RefreshCw } from 'lucide-react';
import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type CSSProperties, type KeyboardEvent } from 'react';
import { composerModelMenuSize, composerModelSubmenuGap, composerModelSubmenuTop } from './anchoredMenu';
import { composerModelMenuEntries, type ComposerLlmGroup, type ComposerLlmOption, type ModelBadge } from './modelCatalog';

interface ModelPickerLabels {
  currentModel: string;
  modelMenuBack: string;
  loadingModels: string;
  noModels: string;
  modelImageInput: string;
  modelTextInput: string;
  modelChatOnly: string;
  modelChatOnlyHint: string;
}

const submenuIcons = {
  'benefit-card': Gift,
  'pay-as-you-go': Coins,
  app: AppWindow,
};

export function ModelCatalogBadge({ badge }: { badge: ModelBadge }) {
  return (
    <span className="model-catalog-badge" title={badge.title || badge.label}>
      {badge.benefitCard && <Gift size={13} aria-hidden="true" />}
      <span>{badge.label}</span>
    </span>
  );
}

function formatContextWindow(value?: number): string {
  if (!value || !Number.isFinite(value) || value <= 0) return '';
  return new Intl.NumberFormat('en', {
    notation: 'compact',
    maximumFractionDigits: 0,
  }).format(value);
}

function menuButtons(menu: HTMLElement | null): HTMLButtonElement[] {
  return menu
    ? Array.from(menu.querySelectorAll<HTMLButtonElement>('button[role^="menuitem"]'))
        .filter((button) => button.closest('[role="menu"]') === menu)
    : [];
}

function submenuButton(menu: HTMLElement | null, id: string): HTMLButtonElement | undefined {
  return menuButtons(menu).find((button) => button.dataset.submenuId === id);
}

function moveMenuFocus(event: KeyboardEvent<HTMLDivElement>) {
  if (!['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) return;
  const buttons = menuButtons(event.currentTarget);
  if (!buttons.length) return;
  event.preventDefault();
  event.stopPropagation();
  const current = buttons.indexOf(document.activeElement as HTMLButtonElement);
  const last = buttons.length - 1;
  const next = event.key === 'Home' ? 0
    : event.key === 'End' ? last
    : event.key === 'ArrowUp' ? (current <= 0 ? last : current - 1)
    : (current + 1) % buttons.length;
  buttons[next].focus();
}

export function ComposerModelPicker({
  groups, activeLlmId, activeLlmOption, modelLabel, loading, labels, onOpen, onSelect,
}: {
  groups: ComposerLlmGroup[];
  activeLlmId: string;
  activeLlmOption?: ComposerLlmOption;
  modelLabel: string;
  loading: boolean;
  labels: ModelPickerLabels;
  onOpen: () => void;
  onSelect: (id: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const [submenuSelection, setSubmenuSelection] = useState<{ id: string; openedByHover: boolean } | null>(null);
  const [size, setSize] = useState<ReturnType<typeof composerModelMenuSize>>();
  const [submenuPosition, setSubmenuPosition] = useState<{ left: number; top: number }>();
  const rootRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);
  const submenuRef = useRef<HTMLDivElement>(null);
  const backButtonRef = useRef<HTMLButtonElement>(null);
  const primaryScrollTop = useRef(0);
  const previousCompactSubmenuId = useRef<string | undefined>(undefined);
  const hoverTimer = useRef<number | undefined>(undefined);
  const menuId = useId();
  const nestedMenuId = `${menuId}-submenu`;
  const sections = useMemo(() => groups.map((group) => ({
    ...group, entries: composerModelMenuEntries(group.options),
  })), [groups]);
  const branches = sections.flatMap((section) => section.entries.filter((entry) => entry.kind === 'submenu'));
  const hasSubmenus = branches.length > 0;
  const submenuWidth = size?.submenuWidth;
  const activeSubmenu = branches.find((entry) => entry.submenu.id === submenuSelection?.id);
  const sideSubmenu = submenuWidth ? activeSubmenu : undefined;
  const compactSubmenu = !submenuWidth && !submenuSelection?.openedByHover ? activeSubmenu : undefined;
  const compactSubmenuId = compactSubmenu?.submenu.id;
  const sideSubmenuId = sideSubmenu?.submenu.id;
  const activeChatOnly = activeLlmOption?.supportsToolCall === false;

  const cancelPendingHover = useCallback(() => {
    if (hoverTimer.current !== undefined) window.clearTimeout(hoverTimer.current);
    hoverTimer.current = undefined;
  }, []);

  const closeMenu = useCallback(() => {
    cancelPendingHover();
    setSubmenuSelection(null);
    setOpen(false);
  }, [cancelPendingHover]);

  useEffect(() => {
    if (!open) return;
    const closeOnOutside = (event: PointerEvent | FocusEvent) => {
      if (event.target instanceof Node && !rootRef.current?.contains(event.target)) closeMenu();
    };
    document.addEventListener('pointerdown', closeOnOutside);
    document.addEventListener('focusin', closeOnOutside);
    return () => {
      document.removeEventListener('pointerdown', closeOnOutside);
      document.removeEventListener('focusin', closeOnOutside);
      cancelPendingHover();
    };
  }, [open, closeMenu, cancelPendingHover]);

  useLayoutEffect(() => {
    const anchor = rootRef.current;
    const menu = menuRef.current;
    if (!open || !anchor || !menu) return;
    const conversationPane = anchor.closest('.conversation-pane');
    const composerArea = anchor.closest('.composer-area');
    const updateSize = () => {
      const pane = conversationPane?.getBoundingClientRect();
      const next = composerModelMenuSize(anchor.getBoundingClientRect().left, menu.getBoundingClientRect().bottom, {
        top: Math.max(0, pane?.top ?? 0),
        right: Math.min(window.innerWidth, pane?.right ?? window.innerWidth),
      }, hasSubmenus);
      setSize((current) => current?.width === next.width && current.maxHeight === next.maxHeight &&
        current.submenuWidth === next.submenuWidth ? current : next);
    };
    updateSize();
    window.addEventListener('resize', updateSize);
    const observer = new ResizeObserver(updateSize);
    observer.observe(anchor);
    if (conversationPane) observer.observe(conversationPane);
    if (composerArea) observer.observe(composerArea);
    return () => {
      window.removeEventListener('resize', updateSize);
      observer.disconnect();
    };
  }, [open, hasSubmenus]);

  useLayoutEffect(() => {
    if (submenuWidth) return;
    cancelPendingHover();
    setSubmenuSelection((current) => current?.openedByHover ? null : current);
  }, [cancelPendingHover, submenuWidth]);

  useLayoutEffect(() => {
    const previousId = previousCompactSubmenuId.current;
    previousCompactSubmenuId.current = compactSubmenuId;
    const menu = menuRef.current;
    if (!menu) return;
    if (compactSubmenuId) {
      menu.scrollTop = 0;
      backButtonRef.current?.focus({ preventScroll: true });
    } else if (previousId) {
      menu.scrollTop = primaryScrollTop.current;
      (submenuButton(menu, previousId) ?? menuButtons(menu)[0])?.focus();
    }
  }, [compactSubmenuId]);

  useLayoutEffect(() => {
    const anchor = rootRef.current;
    const menu = menuRef.current;
    const submenu = submenuRef.current;
    if (!sideSubmenuId || !submenuWidth || !anchor || !menu || !submenu) return;
    const button = submenuButton(menu, sideSubmenuId);
    if (!button) return;
    const conversationPane = anchor.closest('.conversation-pane');
    const positionSubmenu = () => {
      const menuRect = menu.getBoundingClientRect();
      const buttonRect = button.getBoundingClientRect();
      if (buttonRect.bottom <= menuRect.top || buttonRect.top >= menuRect.bottom) {
        setSubmenuSelection(null);
        return;
      }
      const anchorRect = anchor.getBoundingClientRect();
      const top = composerModelSubmenuTop(buttonRect.top, submenu.getBoundingClientRect().height, {
        top: Math.max(0, conversationPane?.getBoundingClientRect().top ?? 0),
        bottom: menuRect.bottom,
      });
      const next = { left: menuRect.right - anchorRect.left + composerModelSubmenuGap, top: top - anchorRect.top };
      setSubmenuPosition((current) => current?.left === next.left && current.top === next.top ? current : next);
    };
    positionSubmenu();
    menu.addEventListener('scroll', positionSubmenu);
    window.addEventListener('resize', positionSubmenu);
    const observer = new ResizeObserver(positionSubmenu);
    observer.observe(menu);
    observer.observe(submenu);
    if (conversationPane) observer.observe(conversationPane);
    return () => {
      menu.removeEventListener('scroll', positionSubmenu);
      window.removeEventListener('resize', positionSubmenu);
      observer.disconnect();
    };
  }, [sideSubmenuId, submenuWidth, size?.maxHeight]);

  function showMenu(focus?: 'first' | 'last') {
    setOpen(true);
    if (!open) onOpen();
    if (focus) requestAnimationFrame(() => {
      const buttons = menuButtons(menuRef.current);
      (focus === 'last' ? buttons.at(-1) : buttons[0])?.focus();
    });
  }

  function openSubmenu(id: string, focus: boolean) {
    cancelPendingHover();
    primaryScrollTop.current = menuRef.current?.scrollTop ?? 0;
    setSubmenuSelection({ id, openedByHover: false });
    if (submenuWidth && focus) requestAnimationFrame(() => {
      const buttons = menuButtons(submenuRef.current);
      (buttons.find((item) => item.getAttribute('aria-checked') === 'true') || buttons[0])?.focus();
    });
  }

  function scheduleHover(id?: string) {
    cancelPendingHover();
    hoverTimer.current = window.setTimeout(() => {
      hoverTimer.current = undefined;
      setSubmenuSelection((current) => {
        if (!id) return null;
        return current?.id === id ? current : { id, openedByHover: true };
      });
    }, 120);
  }

  function returnToModelList() {
    cancelPendingHover();
    setSubmenuSelection(null);
    if (sideSubmenuId) submenuButton(menuRef.current, sideSubmenuId)?.focus();
  }

  function handleEscape(event: KeyboardEvent<HTMLDivElement>) {
    if (!open || !['Escape', 'ArrowLeft'].includes(event.key)) return;
    if (event.key === 'ArrowLeft' && !compactSubmenu && !submenuRef.current?.contains(event.target as Node)) return;
    event.preventDefault();
    event.stopPropagation();
    if (compactSubmenu || sideSubmenu) {
      returnToModelList();
    } else {
      closeMenu();
      triggerRef.current?.focus();
    }
  }

  function renderModel(option: ComposerLlmOption, inSubmenu = false) {
    const selected = option.id === activeLlmId;
    const context = formatContextWindow(option.contextWindowSize);
    const details = [option.label, option.detail, option.description, option.badge?.title || option.badge?.label]
      .filter(Boolean).join('\n');
    return (
      <button
        key={option.id} type="button" role="menuitemradio" aria-checked={selected} tabIndex={-1}
        title={details}
        className={`composer-model-option${selected ? ' composer-model-option--active' : ''}`}
        onPointerEnter={!inSubmenu && submenuWidth
          ? (event) => { if (event.pointerType !== 'touch') scheduleHover(); }
          : undefined}
        onClick={() => { onSelect(option.id); closeMenu(); triggerRef.current?.focus(); }}
      >
        <span className="composer-model-option-primary">
          {option.supportsImageInput !== undefined && (
            option.supportsImageInput
              ? <ImageIcon size={18} className="composer-model-option-icon" role="img" aria-label={labels.modelImageInput} />
              : <FileText size={18} className="composer-model-option-icon" role="img" aria-label={labels.modelTextInput} />
          )}
          <span className="composer-model-option-label">{option.label}</span>
          {option.detail && <span className="composer-model-option-detail">({option.detail})</span>}
        </span>
        <span className="composer-model-option-trailing">
          {option.supportsToolCall === false && <ModelCatalogBadge badge={{ label: labels.modelChatOnly, title: labels.modelChatOnlyHint }} />}
          {option.modelEndpoint === '/v1/responses' && <ModelCatalogBadge badge={{ label: 'Responses' }} />}
          {option.badge && <ModelCatalogBadge badge={option.badge} />}
          {selected && <Check size={16} aria-hidden="true" />}
          {context && <span className="composer-model-option-context">{context}</span>}
        </span>
      </button>
    );
  }

  return (
    <div ref={rootRef} className="relative min-w-0" onKeyDown={handleEscape}>
      <button
        ref={triggerRef} type="button" className="composer-model-selector"
        aria-haspopup="menu" aria-expanded={open} aria-controls={open ? menuId : undefined}
        aria-label={`${labels.currentModel} · ${modelLabel}${activeChatOnly ? ` · ${labels.modelChatOnly}` : ''}`}
        title={activeChatOnly ? `${modelLabel}\n${labels.modelChatOnlyHint}` : modelLabel}
        onClick={(event) => { if (open) closeMenu(); else showMenu(event.detail === 0 ? 'first' : undefined); }}
        onKeyDown={(event) => {
          if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
          event.preventDefault();
          showMenu(event.key === 'ArrowUp' ? 'last' : 'first');
        }}
      >
        {activeLlmOption?.supportsImageInput !== undefined && (
          activeLlmOption.supportsImageInput
            ? <ImageIcon size={13} className="shrink-0" aria-hidden="true" />
            : <FileText size={13} className="shrink-0" aria-hidden="true" />
        )}
        <span className="composer-model-label">{modelLabel}</span>
        {activeChatOnly && <span className="shrink-0 whitespace-nowrap">· {labels.modelChatOnly}</span>}
        {loading
          ? <RefreshCw size={13} className="shrink-0 animate-spin" aria-hidden="true" />
          : <ChevronUp size={13} className="shrink-0" aria-hidden="true" />}
      </button>
      {open && (
        <div
          id={menuId} ref={menuRef} role="menu" aria-label={compactSubmenu?.submenu.label ?? labels.currentModel}
          className={`composer-model-menu${compactSubmenu ? ' composer-model-menu--compact-submenu' : ''}`}
          style={size && { width: size.width, '--composer-model-menu-height': `${size.maxHeight}px` } as CSSProperties}
          onKeyDown={moveMenuFocus}
        >
          {compactSubmenu ? (
            <>
              <div className="composer-model-menu-header" role="presentation">
                <button
                  ref={backButtonRef} type="button" role="menuitem" tabIndex={-1} className="composer-model-menu-back"
                  aria-label={labels.modelMenuBack} title={labels.modelMenuBack} onClick={returnToModelList}
                >
                  <ChevronLeft size={18} aria-hidden="true" />
                </button>
                <span className="composer-model-menu-title">{compactSubmenu.submenu.label}</span>
              </div>
              {compactSubmenu.options.map((option) => renderModel(option, true))}
            </>
          ) : sections.length ? sections.map((section) => (
            <div className="composer-model-group" key={section.origin} role="group" aria-label={section.label}>
              <div className="composer-model-group-title" role="presentation">{section.label}</div>
              {section.entries.map((entry) => {
                if (entry.kind === 'model') return renderModel(entry.option);
                const { submenu } = entry;
                const SubmenuIcon = submenuIcons[submenu.kind];
                const expanded = sideSubmenuId === submenu.id;
                const selectedOption = entry.options.find((option) => option.id === activeLlmId);
                const title = submenu.title || submenu.label;
                return (
                  <button
                    key={submenu.id} data-submenu-id={submenu.id}
                    type="button" role="menuitem" tabIndex={-1} aria-haspopup="menu" aria-expanded={expanded}
                    aria-controls={expanded ? nestedMenuId : undefined}
                    title={selectedOption ? `${title} · ${selectedOption.label}` : title}
                    className={`composer-model-option${expanded ? ' composer-model-option--active' : ''}`}
                    onPointerEnter={submenuWidth
                      ? (event) => { if (event.pointerType !== 'touch') scheduleHover(submenu.id); }
                      : undefined}
                    onClick={(event) => openSubmenu(submenu.id, event.detail === 0)}
                    onKeyDown={(event) => {
                      if (event.key !== 'ArrowRight') return;
                      event.preventDefault();
                      openSubmenu(submenu.id, true);
                    }}
                  >
                    <span className="composer-model-option-primary">
                      <SubmenuIcon size={18} className="composer-model-option-icon" aria-hidden="true" />
                      <span className="composer-model-option-label">{submenu.label}</span>
                    </span>
                    {selectedOption && (
                      <span className="composer-model-option-selection">{selectedOption.label}</span>
                    )}
                    <span className="composer-model-option-trailing">
                      {selectedOption && <Check size={16} aria-hidden="true" />}
                      <ChevronRight size={16} aria-hidden="true" />
                    </span>
                  </button>
                );
              })}
            </div>
          )) : <div className="composer-model-menu-empty">{loading ? labels.loadingModels : labels.noModels}</div>}
        </div>
      )}
      {open && sideSubmenu && (
        <div
          id={nestedMenuId} ref={submenuRef} className="composer-model-submenu--side" role="menu"
          aria-label={sideSubmenu.submenu.label}
          style={{
            ...submenuPosition,
            width: submenuWidth,
            visibility: submenuPosition ? undefined : 'hidden',
            '--composer-model-menu-height': `${size?.maxHeight ?? 0}px`,
          } as CSSProperties}
          onKeyDown={moveMenuFocus}
          onPointerEnter={cancelPendingHover}
        >
          <div className="composer-model-group-title" role="presentation">{sideSubmenu.submenu.label}</div>
          {sideSubmenu.options.map((option) => renderModel(option, true))}
        </div>
      )}
    </div>
  );
}
