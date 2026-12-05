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
    prev.totpByItemId !== next.totpByItemId
  );
}

export function shouldSkipTotpTickRender(next: PopupState, widgetsUpdated: boolean): boolean {
  return widgetsUpdated || next.itemFormMode !== "none" || next.reprompt !== null;
}
