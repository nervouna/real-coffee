import type { ContentScriptPushMessage } from "../shared/messages.ts";
import { selectMatchingFrameIds, type TabFrame } from "../shared/frames.ts";

export interface QuickFillDeps {
  getFrames(tabId: number): Promise<TabFrame[]>;
  hasMatch(url: string): Promise<boolean>;
  send(tabId: number, message: ContentScriptPushMessage, frameId: number): Promise<unknown>;
}

export async function selectQuickFillFrames(
  tabId: number,
  deps: Pick<QuickFillDeps, "getFrames" | "hasMatch">,
): Promise<number[]> {
  return selectMatchingFrameIds(await deps.getFrames(tabId), deps.hasMatch);
}

export async function pushQuickFill(
  tabId: number,
  frameIds: number[],
  send: QuickFillDeps["send"],
): Promise<void> {
  const push: ContentScriptPushMessage = { type: "content:quickFill" };
  for (const frameId of frameIds) {
    try {
      await send(tabId, push, frameId);
    } catch {
    }
  }
}

export async function dispatchQuickFill(
  tabId: number,
  deps: QuickFillDeps,
  options: { fallbackToTopFrame?: boolean } = {},
): Promise<number[]> {
  let frameIds = await selectQuickFillFrames(tabId, deps);
  if (frameIds.length === 0 && options.fallbackToTopFrame !== false) {
    frameIds = [0];
  }
  await pushQuickFill(tabId, frameIds, deps.send);
  return frameIds;
}
