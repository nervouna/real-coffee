import { CARD_FIELD_KINDS, cardOrigin, type CardField, type CardFieldKind } from "../shared/card.ts";
import { orderFillableFrames, type TabFrame } from "../shared/frames.ts";
import type { RuntimeResponseFor } from "../shared/messages.ts";
import type { VaultCard, VaultStatus } from "../shared/types.ts";
import type { ActiveTabInfo, PopupEnvironment } from "./types.ts";

export type CardEnvironment = Pick<PopupEnvironment, "getActiveTab" | "getTabFrames" | "sendCardMessage"> & {
  sendRuntimeMessage(request: { type: "vault:getStatus"; cardFill: true }): Promise<RuntimeResponseFor<"vault:getStatus">>;
};

interface CardDocument {
  frameId: number;
  documentId: string;
  url: string;
  origin: string;
}

interface CardFrame extends CardDocument {
  fields: CardField[];
}

export interface CardPage {
  tabId: number;
  url: string;
  origin: string;
  documentId: string;
  cardSession: string;
  frames: CardFrame[];
}

function cardDocuments(frames: TabFrame[]): CardDocument[] {
  const frameIds = new Set<number>();
  const documentIds = new Set<string>();
  for (const frame of frames) {
    if (frameIds.has(frame.frameId) || (frame.documentId && documentIds.has(frame.documentId))) {
      return [];
    }
    frameIds.add(frame.frameId);
    if (frame.documentId) {
      documentIds.add(frame.documentId);
    }
  }
  const documents: CardDocument[] = [];
  for (const { frameId, documentId, url, parentFrameId } of orderFillableFrames(frames)) {
    const origin = cardOrigin(url);
    if (!origin || !Number.isSafeInteger(frameId) || frameId < 0 || typeof documentId !== "string" || !documentId.trim()) {
      continue;
    }
    if ((frameId === 0) !== (parentFrameId === -1)) {
      continue;
    }
    documents.push({ frameId, documentId, url, origin });
  }
  return documents;
}

export function validField(field: unknown): field is CardField {
  return field !== null && typeof field === "object" &&
    "id" in field && Number.isSafeInteger(field.id) &&
    "kind" in field && CARD_FIELD_KINDS.some((kind) => field.kind === kind);
}

async function queryFields(
  env: CardEnvironment,
  tabId: number,
  frame: CardDocument,
): Promise<CardField[] | null> {
  try {
    const answer = await env.sendCardMessage(tabId, frame.frameId, frame.documentId, {
      type: "content:cardFields",
      url: frame.url,
    });
    return Array.isArray(answer) && answer.every(validField) ? answer : null;
  } catch {
    return null;
  }
}

export async function findCardPage(env: CardEnvironment, tab: ActiveTabInfo): Promise<CardPage | null> {
  const { id: tabId, url } = tab;
  if (tabId === null || !url) {
    return null;
  }
  const documents = cardDocuments(await env.getTabFrames(tabId));
  const top = documents.find((frame) => frame.frameId === 0 && frame.url === url);
  if (!top) {
    return null;
  }
  const hits = await Promise.all(documents.map(async (frame) => {
    const fields = await queryFields(env, tabId, frame);
    if (!fields || (frame !== top && !fields.length)) {
      return null;
    }
    return { ...frame, fields };
  }));
  const frames = hits.filter((hit) => hit !== null);
  if (frames[0]?.frameId !== 0 || !frames.some((frame) => frame.fields.length)) {
    return null;
  }
  const check = await env.sendRuntimeMessage({ type: "vault:getStatus", cardFill: true });
  if (!check.ok || check.result.status !== "unlocked") {
    return null;
  }
  const { cardSession } = check.result;
  if (typeof cardSession !== "string" || !cardSession.trim()) {
    return null;
  }
  return { tabId, url, origin: top.origin, documentId: top.documentId, cardSession, frames };
}

export async function currentCardFrames(
  env: CardEnvironment,
  page: CardPage,
): Promise<{ status: VaultStatus | null; frames: CardFrame[] }> {
  const { tabId } = page;
  const targets = await Promise.all(page.frames.map(async (frame) => {
    const current = await queryFields(env, tabId, frame);
    if (!current) {
      return null;
    }
    const fields = frame.fields.filter(({ kind, id }) =>
      current.some((field) => field.kind === kind && field.id === id),
    );
    return { ...frame, fields };
  }));
  const check = await env.sendRuntimeMessage({ type: "vault:getStatus", cardFill: true });
  const status = check.ok ? check.result : null;
  if (status?.status !== "unlocked" || status.cardSession !== page.cardSession) {
    return { status, frames: [] };
  }
  const [tab, frames] = await Promise.all([env.getActiveTab(), env.getTabFrames(tabId)]);
  if (!sameCardPage(page, tab, frames)) {
    return { status, frames: [] };
  }
  const matches = targets.filter((target) => target !== null);
  if (matches.length !== page.frames.length || !matches.some((target) => target.fields.length)) {
    return { status, frames: [] };
  }
  return { status, frames: matches };
}

export function sameCardPage(page: CardPage, tab: ActiveTabInfo, frames: TabFrame[]): boolean {
  const documents = cardDocuments(frames);
  const top = documents.find((frame) => frame.frameId === 0);
  if (tab.id !== page.tabId || tab.url !== page.url || top?.documentId !== page.documentId || top.url !== page.url) {
    return false;
  }
  return page.frames.every((target) => documents.some((frame) =>
    frame.frameId === target.frameId && frame.documentId === target.documentId &&
    frame.url === target.url && frame.origin === target.origin,
  ));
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
  env: CardEnvironment,
  page: CardPage,
  card: VaultCard,
  approved: ReadonlySet<string>,
): Promise<number> {
  const values = cardValues(card);
  const counts = await Promise.all(page.frames.map(async (frame) => {
    if (frame.origin !== page.origin && !approved.has(frame.origin)) {
      return 0;
    }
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
      const answer = await env.sendCardMessage(page.tabId, frame.frameId, frame.documentId, {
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
