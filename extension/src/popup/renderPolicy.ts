import type { PopupState } from "./types.ts";

export function isOnlyTotpChanged(prev: PopupState | null, next: PopupState): boolean {
  if (!prev) {
    return false;
  }
  return (
    prev.loading === next.loading &&
    prev.busyAction === next.busyAction &&
    prev.status === next.status &&
    prev.activeViewTab === next.activeViewTab &&
    prev.showSettingsInAuth === next.showSettingsInAuth &&
    prev.notice === next.notice &&
    prev.matches === next.matches &&
    prev.selectedItem === next.selectedItem &&
    prev.itemFormMode === next.itemFormMode &&
    prev.reprompt === next.reprompt &&
    prev.cardConsent === next.cardConsent &&
    prev.totpByItemId !== next.totpByItemId
  );
}

export function isTotpTick(prev: PopupState | null, next: PopupState): boolean {
  if (!prev || !isOnlyTotpChanged(prev, next)) {
    return false;
  }
  const before = Object.keys(prev.totpByItemId);
  const after = Object.keys(next.totpByItemId);
  return before.length === after.length && after.every((id) => id in prev.totpByItemId);
}
