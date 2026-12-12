import { CEREMONY_ID_PARAM, REPROMPT_PAGE_PATH, type RepromptWindowOpener } from "./repromptVerification.ts";

export interface RepromptWindowCreateData {
  url: string;
  type: "popup";
  focused: boolean;
  width: number;
  height: number;
}

export interface RepromptWindowDeps {
  windows: {
    create(createData: RepromptWindowCreateData): Promise<{ id?: number } | undefined>;
    remove(windowId: number): Promise<void>;
  };
  getURL: (path: string) => string;
}

export function createRepromptWindowOpener(deps: RepromptWindowDeps): RepromptWindowOpener {
  return {
    async open(ceremonyId) {
      const query = new URLSearchParams({ [CEREMONY_ID_PARAM]: ceremonyId });
      const created = await deps.windows.create({
        url: deps.getURL(`${REPROMPT_PAGE_PATH}?${query}`),
        type: "popup",
        focused: true,
        width: 420,
        height: 360,
      });
      const windowId = created?.id;
      if (typeof windowId !== "number") {
        throw new Error("The master password window did not open");
      }
      return windowId;
    },
    async close(windowId) {
      try {
        await deps.windows.remove(windowId);
      } catch {}
    },
  };
}
