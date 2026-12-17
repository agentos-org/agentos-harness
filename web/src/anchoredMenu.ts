/** Place a right-aligned floating menu without enlarging its scroll container. */
export function anchoredMenuPosition(
  anchor: { right: number; top: number; bottom: number },
  menu: { width: number; height: number },
  viewport: { width: number; height: number },
): { left: number; top: number } {
  const gap = 4;
  const edge = 8;
  const below = anchor.bottom + gap;
  const top = below + menu.height <= viewport.height - edge
    ? below : anchor.top - menu.height - gap;
  return {
    left: Math.max(edge, Math.min(anchor.right - menu.width, viewport.width - menu.width - edge)),
    top: Math.max(edge, Math.min(top, viewport.height - menu.height - edge)),
  };
}

export const composerModelSubmenuGap = 6;

/** Keep the upward-opening model menu inside the visible conversation pane. */
export function composerModelMenuSize(
  anchorLeft: number,
  menuBottom: number,
  boundary: { top: number; right: number },
  hasSubmenus = false,
): { width: number; maxHeight: number; submenuWidth?: number } {
  const topInset = 8;
  const rightInset = 24;
  const availableWidth = Math.max(0, boundary.right - anchorLeft - rightInset);
  const spaceForSubmenu = availableWidth - 320 - composerModelSubmenuGap;
  const submenuWidth = hasSubmenus && spaceForSubmenu >= 288 ? Math.min(320, spaceForSubmenu) : undefined;
  return {
    width: Math.min(672, submenuWidth ? availableWidth - submenuWidth - composerModelSubmenuGap : availableWidth),
    maxHeight: Math.max(0, Math.floor(menuBottom - boundary.top - topInset)),
    ...(submenuWidth ? { submenuWidth } : {}),
  };
}

export function composerModelSubmenuTop(
  triggerTop: number,
  submenuHeight: number,
  bounds: { top: number; bottom: number },
): number {
  return Math.max(bounds.top + 8, Math.min(triggerTop, bounds.bottom - submenuHeight));
}
