import { renderCardConsent } from "../popup/views/vaultView.ts";

export function showCardConsent(port: chrome.runtime.Port): void {
  port.onMessage.addListener(({ topOrigin, origins }) => {
    const panel = renderCardConsent({
      topOrigin,
      origins,
      respond(approved) {
        port.postMessage(approved ? [...approved] : null);
      },
    });
    document.body.replaceChildren(panel);
  });
}
