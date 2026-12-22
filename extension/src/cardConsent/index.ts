import { showCardConsent } from "./view.ts";

const port = chrome.runtime.connect({ name: "card-consent" });
port.onDisconnect.addListener(() => window.close());
window.addEventListener("pagehide", () => port.disconnect(), { once: true });
showCardConsent(port);
