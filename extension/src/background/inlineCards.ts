import {
  currentCardFrames,
  fillCardFrames,
  findCardPage,
  sameCardPage,
  validField,
  type CardEnvironment,
  type CardPage,
} from "../popup/cardFill.ts";
import type { CardField, CardSuggestion, CardValue, InlineCardMessage } from "../shared/card.ts";
import { getTabFrames } from "../shared/frames.ts";
import type { RuntimeResultMap } from "../shared/messages.ts";
import {
  isRepromptSummary,
  requiresReprompt,
  type ReleasedVaultItem,
  type VaultCard,
  type VaultItem,
  type VaultItemSummary,
} from "../shared/types.ts";
import { chooseCard } from "./cardConsent.ts";
import type { ContentCaller } from "./senderPolicy.ts";

interface CardVault {
  status(): Promise<RuntimeResultMap["vault:getStatus"]>;
  search(): Promise<VaultItemSummary[]>;
  read(id: string, recordUsage: boolean): Promise<ReleasedVaultItem>;
}

interface Selection {
  id: string;
  version: string | null;
}

interface Menu {
  key: string;
  caller: ContentCaller;
  page: CardPage;
  anchor: CardField;
}

interface Attempt {
  controller: AbortController;
  expiresAt: number;
  account?: string;
  watchedFrames?: Set<number>;
  menu?: Menu;
  deliveries: Map<string, Delivery>;
}

interface Delivery {
  tabId: number;
  frame: CardPage["frames"][number];
  values: CardValue[];
  current: () => Promise<boolean>;
  released: number;
}

function matches(caller: ContentCaller, page: CardPage, frame: CardPage["frames"][number]): boolean {
  return caller.tabId === page.tabId && caller.frameId === frame.frameId &&
    caller.documentId === frame.documentId && caller.url === frame.url && caller.origin === frame.origin;
}

function hasAnchor(caller: ContentCaller, page: CardPage, anchor: CardField): boolean {
  return page.frames.some((frame) => matches(caller, page, frame) &&
    frame.fields.some(({ id, kind }) => id === anchor.id && kind === anchor.kind),
  );
}

async function activeTab() {
  const tabs = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  const tab = tabs.length === 1 ? tabs[0] : undefined;
  const url = tab?.pendingUrl ? null : tab?.url ?? null;
  return { id: tab?.id ?? null, url, windowId: tab?.windowId, title: null };
}

function fresh(attempt: Attempt): boolean {
  if (Date.now() >= attempt.expiresAt) {
    attempt.controller.abort();
  }
  return !attempt.controller.signal.aborted;
}

function watchPage(tabId: number, windowId: number, attempt: Attempt): void {
  const { controller } = attempt;
  const events = [
    chrome.webNavigation.onBeforeNavigate,
    chrome.webNavigation.onCommitted,
    chrome.webNavigation.onHistoryStateUpdated,
    chrome.webNavigation.onReferenceFragmentUpdated,
  ];
  const navigate = (event: chrome.webNavigation.WebNavigationBaseCallbackDetails) => {
    if (event.tabId === tabId && (!attempt.watchedFrames || attempt.watchedFrames.has(event.frameId))) {
      controller.abort();
    }
  };
  const activated = (event: { windowId: number; tabId: number }) => {
    if (event.windowId === windowId && event.tabId !== tabId) {
      controller.abort();
    }
  };
  const removed = (id: number) => {
    if (id === tabId) {
      controller.abort();
    }
  };
  for (const event of events) {
    event.addListener(navigate);
  }
  chrome.tabs.onActivated.addListener(activated);
  chrome.tabs.onRemoved.addListener(removed);
  chrome.tabs.onDetached.addListener(removed);
  const expiry = setTimeout(() => controller.abort(), attempt.expiresAt - Date.now());
  if (typeof expiry === "object") {
    expiry.unref();
  }
  controller.signal.addEventListener("abort", () => {
    clearTimeout(expiry);
    for (const event of events) {
      event.removeListener(navigate);
    }
    chrome.tabs.onActivated.removeListener(activated);
    chrome.tabs.onRemoved.removeListener(removed);
    chrome.tabs.onDetached.removeListener(removed);
  }, { once: true });
}

function usage(item: VaultItemSummary): number {
  const favoriteBoost = item.favorite ? 2_000 : 0;
  return item.score - favoriteBoost;
}

async function version(item: VaultItem): Promise<string> {
  const { id, revisionDate, name, card } = item;
  const data = JSON.stringify([
    id, revisionDate, name, card?.number, card?.cardholderName, card?.expMonth, card?.expYear, card?.code, card?.brand,
  ]);
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(data));
  return Array.from(new Uint8Array(hash)).join(".");
}

function suggestion(name: string, card?: VaultCard | null): CardSuggestion {
  const digits = card?.number?.replace(/[\s-]/g, "");
  const lastFour = digits && /^\d{5,}$/.test(digits) ? digits.slice(-4) : null;
  let title = name
    .replace(/\b(?:0?[1-9]|1[0-2])\s*[/-]\s*(?:\d{2}|\d{4})\b/g, "••••")
    .replace(/\d(?:[ .-]?\d){7,}/g, "••••");
  if (card?.code) {
    title = title.replaceAll(card.code, "•••");
  }
  return { name: title, lastFour };
}

async function describe(vault: CardVault, summary: VaultItemSummary) {
  const { id, name } = summary;
  if (requiresReprompt(summary)) {
    return { selection: { id, version: null }, card: suggestion(name) };
  }
  const item = await vault.read(id, false);
  if (item.id !== id || item.cipherType !== "card") {
    return null;
  }
  if (isRepromptSummary(item) || requiresReprompt(item)) {
    return { selection: { id, version: null }, card: suggestion(item.name) };
  }
  if (item.deletedDate) {
    return null;
  }
  return { selection: { id, version: await version(item) }, card: suggestion(item.name, item.card) };
}

export class InlineCards {
  private readonly vault: CardVault;
  private active: Attempt | null = null;

  constructor(vault: CardVault) {
    this.vault = vault;
  }

  cancel(): void {
    this.active?.controller.abort();
  }

  private async status(attempt: Attempt) {
    const status = await this.vault.status();
    const account = JSON.stringify([status.transport, status.email, status.baseUrl]);
    attempt.account ??= account;
    if (status.status !== "unlocked" || attempt.account !== account) {
      attempt.controller.abort();
    }
    return status;
  }

  private environment(caller: ContentCaller, anchor: CardField, attempt: Attempt): CardEnvironment {
    return {
      getActiveTab: activeTab,
      getTabFrames,
      sendRuntimeMessage: async () => ({ ok: true, result: await this.status(attempt) }),
      async sendCardMessage(tabId, frameId, documentId, message) {
        if (message.type !== "content:cardFields") {
          return null;
        }
        const query: InlineCardMessage = { type: "content:inlineCardFields", url: message.url };
        if (caller.frameId === frameId) {
          query.anchor = anchor;
        }
        return chrome.tabs.sendMessage(tabId, query, { frameId, documentId });
      },
    };
  }

  private async current(page: CardPage, attempt: Attempt): Promise<boolean> {
    const { signal } = attempt.controller;
    if (signal.aborted) {
      return false;
    }
    const status = await this.status(attempt);
    if (status.status !== "unlocked" || status.cardSession !== page.cardSession) {
      return false;
    }
    const [tab, frames] = await Promise.all([activeTab(), getTabFrames(page.tabId)]);
    return fresh(attempt) && sameCardPage(page, tab, frames);
  }

  async prepare(caller: ContentCaller, anchor: CardField): Promise<RuntimeResultMap["vault:inlineCards"]> {
    if (!caller.documentId || !validField(anchor)) {
      return null;
    }
    this.cancel();
    const controller = new AbortController();
    const { signal } = controller;
    const attempt: Attempt = { controller, expiresAt: Date.now() + 60_000, deliveries: new Map() };
    this.active = attempt;
    signal.addEventListener("abort", () => {
      this.active = null;
      attempt.deliveries.clear();
    }, { once: true });
    try {
      const tab = await activeTab();
      if (signal.aborted || tab.id !== caller.tabId || tab.windowId === undefined) {
        return null;
      }
      watchPage(tab.id, tab.windowId, attempt);
      const env = this.environment(caller, anchor, attempt);
      const page = await findCardPage(env, tab);
      if (!page || signal.aborted || !hasAnchor(caller, page, anchor)) {
        return null;
      }
      attempt.watchedFrames = new Set(page.frames.map((frame) => frame.frameId));
      if (!await this.current(page, attempt)) {
        return null;
      }
      const key = crypto.randomUUID();
      attempt.menu = { key, caller, anchor, page };
      return { menu: key };
    } catch {
      return null;
    } finally {
      if (!attempt.menu) {
        controller.abort();
      }
    }
  }

  private async offers(attempt: Attempt) {
    const summaries = (await this.vault.search())
      .filter((entry) => entry.cipherType === "card" && !("deletedDate" in entry && entry.deletedDate))
      .sort((a, b) => usage(b) - usage(a));
    const cards: CardSuggestion[] = [];
    const selections: Selection[] = [];
    for (const summary of summaries) {
      if (!fresh(attempt)) {
        return null;
      }
      const offer = await describe(this.vault, summary);
      if (offer) {
        selections.push(offer.selection);
        cards.push(offer.selection.version === null ? { ...offer.card, reprompt: true } : offer.card);
      }
    }
    return { cards, selections };
  }

  private async selectedCard(selection: Selection): Promise<VaultCard | "reprompt" | null> {
    if (selection.version === null) {
      return "reprompt";
    }
    const item = await this.vault.read(selection.id, false);
    if (item.id !== selection.id || item.cipherType !== "card") {
      return null;
    }
    if (isRepromptSummary(item) || requiresReprompt(item)) {
      return "reprompt";
    }
    if (!item.card || item.deletedDate || await version(item) !== selection.version) {
      return null;
    }
    return item.card;
  }

  private async checkSelection(attempt: Attempt, selection?: Selection): Promise<"ready" | "reprompt" | null> {
    if (!selection || !fresh(attempt)) {
      return null;
    }
    const card = await this.selectedCard(selection);
    if (!card || card === "reprompt") {
      return card;
    }
    return "ready";
  }

  async choose(caller: ContentCaller, key: string): Promise<RuntimeResultMap["vault:chooseInlineCard"]> {
    const attempt = this.active;
    const menu = attempt?.menu;
    if (
      !attempt || !menu || menu.key !== key || !fresh(attempt) ||
      caller.frameId !== menu.caller.frameId || !hasAnchor(caller, menu.page, menu.anchor)
    ) {
      return { filled: 0 };
    }
    attempt.menu = undefined;
    const { signal } = attempt.controller;
    const env = this.environment(caller, menu.anchor, attempt);
    const recheck = async (page: CardPage) => {
      const { frames } = await currentCardFrames(env, page);
      const target = { ...page, frames };
      return fresh(attempt) && hasAnchor(caller, target, menu.anchor) ? target : null;
    };
    try {
      if (!await this.current(menu.page, attempt)) {
        return { filled: 0 };
      }
      const offers = await this.offers(attempt);
      if (!offers) {
        return { filled: 0 };
      }
      const page = await recheck(menu.page);
      if (!page) {
        return { filled: 0 };
      }
      const origins = new Set<string>();
      for (const frame of page.frames) {
        if (frame.fields.length && frame.origin !== page.origin) {
          origins.add(frame.origin);
        }
      }
      const choice = await chooseCard(
        page.origin,
        offers.cards,
        origins,
        (index) => this.checkSelection(attempt, offers.selections[index]),
        signal,
      );
      if (!choice || !fresh(attempt)) {
        return { filled: 0 };
      }
      if (choice === "reprompt") {
        return { filled: 0, reprompt: true };
      }
      const selection = offers.selections[choice.index];
      const target = await recheck(page);
      if (!selection || !target) {
        return { filled: 0 };
      }
      const card = await this.selectedCard(selection);
      if (card === "reprompt") {
        return { filled: 0, reprompt: true };
      }
      if (!card || !await this.current(target, attempt)) {
        return { filled: 0 };
      }
      const current = async () => {
        if (!caller.documentId || await this.checkSelection(attempt, selection) !== "ready") {
          return false;
        }
        const fields = await env.sendCardMessage(caller.tabId, caller.frameId, caller.documentId, {
          type: "content:cardFields", url: caller.url,
        });
        return Array.isArray(fields) && fields.some((field) =>
          validField(field) && field.id === menu.anchor.id && field.kind === menu.anchor.kind,
        ) && this.current(target, attempt);
      };
      const delivery = { ...env, sendCardMessage: this.delivery(attempt, target, current) };
      const filled = await fillCardFrames(delivery, target, card, choice.approved);
      if (filled && !signal.aborted) {
        await this.vault.read(selection.id, true).catch(() => {});
      }
      return { filled };
    } catch {
      return { filled: 0 };
    } finally {
      attempt.controller.abort();
    }
  }

  private delivery(attempt: Attempt, page: CardPage, current: Delivery["current"]): CardEnvironment["sendCardMessage"] {
    return async (tabId, frameId, documentId, message) => {
      const frame = page.frames.find((entry) => entry.documentId === documentId && entry.frameId === frameId);
      if (!frame || attempt.controller.signal.aborted || message.type !== "content:fillCard") {
        return 0;
      }
      const delivery = crypto.randomUUID();
      const entry: Delivery = {
        tabId,
        frame,
        values: message.fields,
        released: 0,
        current,
      };
      attempt.deliveries.set(delivery, entry);
      try {
        const request: InlineCardMessage = { type: "content:inlineCard", url: message.url, delivery };
        const answer = await chrome.tabs.sendMessage(tabId, request, { frameId, documentId });
        return typeof answer === "number" && answer <= entry.released ? answer : 0;
      } finally {
        attempt.deliveries.delete(delivery);
      }
    };
  }

  async receive(caller: ContentCaller, delivery: string, fields: CardField[]): Promise<CardValue[]> {
    const attempt = this.active;
    const entry = attempt?.deliveries.get(delivery);
    if (!entry || !attempt || !Array.isArray(fields) || !fields.every(validField)) {
      return [];
    }
    const { frame } = entry;
    if (
      caller.tabId !== entry.tabId || caller.frameId !== frame.frameId || caller.documentId !== frame.documentId ||
      caller.url !== frame.url || caller.origin !== frame.origin
    ) {
      return [];
    }
    attempt.deliveries.delete(delivery);
    try {
      if (!await entry.current() || attempt.controller.signal.aborted) {
        return [];
      }
      const values = entry.values.filter(({ kind, id }) => fields.some((field) => field.id === id && field.kind === kind));
      entry.released = values.length;
      return values;
    } catch {
      return [];
    }
  }
}
