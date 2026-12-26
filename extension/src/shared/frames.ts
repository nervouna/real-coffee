export interface TabFrame {
  frameId: number;
  parentFrameId: number;
  documentId?: string;
  url: string;
}

export function isFillableFrameUrl(url: string): boolean {
  try {
    const parsed = new URL(url);
    return parsed.protocol === "https:" || parsed.protocol === "http:";
  } catch {
    return false;
  }
}

export function orderFillableFrames(frames: readonly TabFrame[]): TabFrame[] {
  return frames
    .filter((frame) => isFillableFrameUrl(frame.url))
    .sort((a, b) => {
      if (a.frameId === 0 && b.frameId !== 0) {
        return -1;
      }
      if (b.frameId === 0 && a.frameId !== 0) {
        return 1;
      }
      return a.frameId - b.frameId;
    });
}

export async function selectMatchingFrameIds(
  frames: readonly TabFrame[],
  matches: (url: string) => Promise<boolean>,
): Promise<number[]> {
  const selected: number[] = [];
  for (const frame of orderFillableFrames(frames)) {
    let ok = false;
    try {
      ok = await matches(frame.url);
    } catch {
      ok = false;
    }
    if (ok) {
      selected.push(frame.frameId);
    }
  }
  return selected;
}

export async function getFrameDocumentId(tabId: number, frameId: number): Promise<string | null> {
  if (typeof chrome === "undefined" || !chrome.webNavigation?.getFrame) {
    return null;
  }
  try {
    const frame = await chrome.webNavigation.getFrame({ tabId, frameId });
    return typeof frame?.documentId === "string" && frame.documentId.length > 0 ? frame.documentId : null;
  } catch {
    return null;
  }
}

export async function getTabFrames(tabId: number): Promise<TabFrame[]> {
  if (typeof chrome === "undefined" || !chrome.webNavigation?.getAllFrames) {
    return [];
  }
  try {
    const frames = await chrome.webNavigation.getAllFrames({ tabId });
    return (frames ?? []).map((frame) => ({
      frameId: frame.frameId,
      parentFrameId: frame.parentFrameId,
      documentId: frame.documentLifecycle === "active" && !frame.errorOccurred ? frame.documentId : undefined,
      url: frame.url,
    }));
  } catch {
    return [];
  }
}
