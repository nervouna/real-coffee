import type { RuntimeRequest, RuntimeResponseFor } from "../shared/messages.ts";

export async function sendRuntimeMessage<K extends RuntimeRequest["type"]>(
  request: Extract<RuntimeRequest, { type: K }>,
): Promise<RuntimeResponseFor<K>> {
  return (await chrome.runtime.sendMessage(request)) as RuntimeResponseFor<K>;
}

async function renderInitialStatus(): Promise<void> {
  const statusEl = document.getElementById("status-text");
  const accountEl = document.getElementById("account-text");
  const badgeEl = document.getElementById("transport-badge");
  if (!statusEl || !accountEl || !badgeEl) {
    return;
  }

  try {
    const response = await sendRuntimeMessage({ type: "vault:getStatus" });
    if (!response.ok) {
      statusEl.textContent = response.error.message;
      badgeEl.textContent = "error";
      return;
    }
    const status = response.result;
    badgeEl.textContent = status.transport;
    statusEl.textContent = `Status: ${status.status}`;
    accountEl.textContent = status.email ?? "Not signed in";
  } catch {
    statusEl.textContent = "Failed to connect to background service worker";
    badgeEl.textContent = "offline";
  }
}

if (typeof document !== "undefined") {
  void renderInitialStatus();
}
