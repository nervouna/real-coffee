import { CARD_FIELD_KINDS, type CardField, type CardFieldKind } from "../shared/card.ts";
import { orderFillableFrames, type TabFrame } from "../shared/frames.ts";
import type { VaultCard, VaultStatus } from "../shared/types.ts";
import type { ActiveTabInfo, PopupEnvironment } from "./types.ts";

interface CardFrame {
  frameId: number;
  documentId: string;
  url: string;
  fields: CardField[];
}

export interface CardPage {
  tabId: number;
  url: string;
  documentId: string;
  frames: CardFrame[];
}

function validField(field: unknown): field is CardField {
  return field !== null && typeof field === "object" &&
    "id" in field && Number.isSafeInteger(field.id) &&
    "kind" in field && CARD_FIELD_KINDS.some((kind) => field.kind === kind);
}

async function queryFields(env: PopupEnvironment, tabId: number, frame: TabFrame | CardFrame): Promise<CardField[]> {
  if (!Number.isSafeInteger(frame.frameId) || frame.frameId < 0 || !frame.documentId) {
    return [];
  }
  try {
    const answer = await env.sendCardMessage(tabId, frame.frameId, frame.documentId, {
      type: "content:cardFields",
      url: frame.url,
    });
    return Array.isArray(answer) && answer.every(validField) ? answer : [];
  } catch {
    return [];
  }
}

export async function findCardPage(env: PopupEnvironment, tab: ActiveTabInfo): Promise<CardPage | null> {
  const { id: tabId, url } = tab;
  if (tabId === null || !url) {
    return null;
  }
  const frames = orderFillableFrames(await env.getTabFrames(tabId));
  const top = frames.find((frame) => frame.frameId === 0 && frame.url === url);
  if (!top?.documentId) {
    return null;
  }
  const hits = await Promise.all(frames.map(async (frame) => {
    const fields = await queryFields(env, tabId, frame);
    if (!frame.documentId || !fields.length) {
      return null;
    }
    return { frameId: frame.frameId, documentId: frame.documentId, url: frame.url, fields };
  }));
  const targets = hits.filter((hit) => hit !== null);
  return targets.length ? { tabId, url, documentId: top.documentId, frames: targets } : null;
}

export async function currentCardFrames(
  env: PopupEnvironment,
  page: CardPage,
): Promise<{ status: VaultStatus | null; frames: CardFrame[] }> {
  const { tabId } = page;
  const targets = await Promise.all(page.frames.map(async (frame) => {
    const current = await queryFields(env, tabId, frame);
    const fields = frame.fields.filter(({ kind, id }) =>
      current.some((field) => field.kind === kind && field.id === id),
    );
    return { ...frame, fields };
  }));
  const check = await env.sendRuntimeMessage({ type: "vault:getStatus" });
  const status = check.ok ? check.result : null;
  if (status?.status !== "unlocked") {
    return { status, frames: [] };
  }
  const [tab, frames] = await Promise.all([env.getActiveTab(), env.getTabFrames(tabId)]);
  const top = frames.find((frame) => frame.frameId === 0);
  if (tab.id !== tabId || tab.url !== page.url || top?.documentId !== page.documentId || top.url !== page.url) {
    return { status, frames: [] };
  }
  const matches = targets.filter((target) => target.fields.length && frames.some((frame) =>
    frame.frameId === target.frameId && frame.documentId === target.documentId && frame.url === target.url,
  ));
  return { status, frames: matches };
}

function cardValues(card: VaultCard): Record<CardFieldKind, string | null> {
  const month = card.expMonth?.trim().padStart(2, "0");
  const year = card.expYear?.trim();
  const mm = month && /^(0[1-9]|1[0-2])$/.test(month) ? month : null;
  const fullYear = year?.length === 2 ? "20" + year : year;
  const yyyy = fullYear && /^\d{4}$/.test(fullYear) ? fullYear : null;
  return {
    "cc-number": card.number?.replace(/[\s-]/g, "") ?? null,
    "cc-exp-month": mm,
    "cc-exp-year": yyyy,
    "cc-exp": mm && yyyy ? mm + "/" + yyyy : null,
    "cc-csc": card.code,
    "cc-name": card.cardholderName,
    "cc-type": card.brand,
  };
}

export async function fillCardFrames(
  env: PopupEnvironment,
  tabId: number,
  frames: CardFrame[],
  card: VaultCard,
): Promise<number> {
  const values = cardValues(card);
  const counts = await Promise.all(frames.map(async (frame) => {
    const fields = [];
    for (const { id, kind } of frame.fields) {
      const value = values[kind];
      if (value) {
        fields.push({ id, kind, value });
      }
    }
    if (!fields.length) {
      return 0;
    }
    try {
      const answer = await env.sendCardMessage(tabId, frame.frameId, frame.documentId, {
        type: "content:fillCard",
        url: frame.url,
        fields,
      });
      if (typeof answer === "number" && Number.isInteger(answer) && answer > 0 && answer <= fields.length) {
        return answer;
      }
    } catch {
    }
    return 0;
  }));
  return counts.reduce((sum, count) => sum + count, 0);
}
