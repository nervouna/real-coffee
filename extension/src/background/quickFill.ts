import type { ContentScriptPushMessage } from "../shared/messages.ts";
import { selectMatchingFrameIds, type TabFrame } from "../shared/frames.ts";

export interface QuickFillDeps {
  getFrames(tabId: number): Promise<TabFrame[]>;
  hasMatch(url: string): Promise<boolean>;
  send(tabId: number, message: ContentScriptPushMessage, frameId: number): Promise<unknown>;
}

export async function dispatchQuickFill(
  tabId: number,
  deps: QuickFillDeps,
  options: { fallbackToTopFrame?: boolean } = {},
): Promise<number[]> {
  const frames = await deps.getFrames(tabId);
  let frameIds = await selectMatchingFrameIds(frames, deps.hasMatch);
  if (frameIds.length === 0 && options.fallbackToTopFrame !== false) {
    frameIds = [0];
  }
  const push: ContentScriptPushMessage = { type: "content:quickFill" };
  for (const frameId of frameIds) {
    try {
      await deps.send(tabId, push, frameId);
    } catch {
    }
  }
  return frameIds;
}
