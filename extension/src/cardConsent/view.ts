import { el } from "../popup/views/dom.ts";
import { renderCardConsent } from "../popup/views/vaultView.ts";
import type { CardPrompt, CardSuggestion } from "../shared/card.ts";

function renderCards(
  topOrigin: string,
  cards: CardSuggestion[],
  respond: (index: number | null) => void,
): HTMLElement {
  const rows = cards.map((card, index) => {
    const label = el("bdi", { text: card.name });
    let detail = "";
    if (card.reprompt) {
      detail = "Use the toolbar popup";
    } else if (card.lastFour && /^\d{4}$/.test(card.lastFour)) {
      detail = "•••• " + card.lastFour;
    }
    return el("button", {
      type: "button",
      className: "btn card-select",
      onClick: (event) => {
        if (event.isTrusted) {
          respond(index);
        }
      },
    }, [label, detail ? el("span", { className: "muted", text: detail }) : null]);
  });
  return el("section", { className: "panel" }, [
    el("h2", { className: "panel-title", text: "Choose a payment card" }),
    el("span", { className: "field-label", text: "Fill on this checkout page" }),
    el("span", { className: "card-origin mono", text: topOrigin }),
    rows.length
      ? el("div", { className: "card-list" }, rows)
      : el("p", { className: "muted", text: "No saved payment cards" }),
    el("button", {
      type: "button",
      className: "btn card-cancel",
      text: "Cancel",
      onClick: () => respond(null),
    }),
  ]);
}

export function showCardConsent(port: chrome.runtime.Port): void {
  port.onMessage.addListener((prompt: CardPrompt) => {
    let answered = false;
    const respond = (answer: number | string[] | null) => {
      if (answered || !panel.isConnected || document.visibilityState !== "visible" || !document.hasFocus()) {
        return;
      }
      answered = true;
      port.postMessage(answer);
    };
    const panel: HTMLElement = "cards" in prompt
      ? renderCards(prompt.topOrigin, prompt.cards, respond)
      : renderCardConsent({
        ...prompt,
        respond(approved) {
          respond(approved ? [...approved] : null);
        },
      });
    document.body.replaceChildren(panel);
  });
}
