import type { CardField } from "../shared/card.ts";
import type { CardControl } from "./cardFields.ts";
import { cardField } from "./cardFill.ts";
import type { ContentScriptPushMessage } from "../shared/messages.ts";
import {
  DEFAULT_SETTINGS,
  isRepromptSummary,
  type ExtensionSettings,
  type VaultItemSummary,
  type VaultStatus,
} from "../shared/types.ts";
import {
  copyTotpAndToast,
  fillCredentials,
  fillTotpField,
  fillVaultItem,
  type RuntimeSender,
} from "./filler.ts";
import {
  detectForms,
  findFormForInput,
  observeForms,
  type DetectedForm,
  type FormObserverHandle,
} from "./formDetector.ts";
import { InlineDropdown } from "./inlineDropdown.ts";
import { SaveCaptureController } from "./saveCapture.ts";
import { ShadowToast, isOwnUiElement } from "./shadowUi.ts";

function isControl(target: EventTarget | null): target is CardControl {
  return target instanceof HTMLInputElement ||
    (typeof HTMLSelectElement !== "undefined" && target instanceof HTMLSelectElement);
}

const repromptNotice = "This item needs your master password. Fill it from the Real Coffee toolbar popup";

export interface ContentControllerOptions {
  doc: Document;
  sendRuntimeMessage: RuntimeSender;
  win?: Window | null;
  mutationDebounceMs?: number;
}

export class ContentController {
  private readonly doc: Document;
  private readonly win: Window | null;
  private readonly sendRuntimeMessage: RuntimeSender;
  private readonly toast: ShadowToast;
  private readonly dropdown: InlineDropdown;
  private readonly saveCapture: SaveCaptureController;
  private readonly mutationDebounceMs: number;
  private settings: ExtensionSettings = DEFAULT_SETTINGS;
  private captureAllowedHere = false;
  private forms: DetectedForm[] = [];
  private cardAnchor: CardControl | null = null;
  private pendingCard: CardControl | null = null;
  private menuRevision = 0;
  private activeInput: HTMLInputElement | null = null;
  private formObserver: FormObserverHandle | null = null;
  private autofilledOnLoad = false;
  private started = false;

  private readonly onFocusInBound: (event: Event) => void;
  private readonly onKeyDownBound: (event: Event) => void;
  private readonly onRepositionBound: () => void;

  constructor(options: ContentControllerOptions) {
    this.doc = options.doc;
    this.win = options.win ?? null;
    this.sendRuntimeMessage = options.sendRuntimeMessage;
    this.mutationDebounceMs = options.mutationDebounceMs ?? 150;
    this.toast = new ShadowToast(this.doc);
    this.dropdown = new InlineDropdown(this.doc, {
      onSelectItem: (item) => {
        void this.selectAndFillItem(item);
      },
      onUnlockBiometrics: () => {
        void this.unlockWithBiometricsAndRefresh();
      },
      onLockedAction: (mode) => {
        this.toast.show(
          mode === "signedOut"
            ? "Sign in from the Real Coffee toolbar icon"
            : "Unlock from the Real Coffee toolbar icon",
        );
      },
    });
    this.saveCapture = new SaveCaptureController(this.doc, {
      sendRuntimeMessage: this.sendRuntimeMessage,
      toast: this.toast,
      isEnabled: () => this.settings.askToSaveLogins && this.captureAllowedHere,
    });

    this.onFocusInBound = (event: Event) => {
      const target = event.target;
      if (!target || isOwnUiElement(target as Node)) {
        return;
      }
      if (isControl(target)) {
        this.handleInputFocus(target);
      } else if (this.cardAnchor) {
        this.dismissCardMenu();
      }
    };

    this.onKeyDownBound = (event: Event) => {
      if (event.isTrusted !== true || !this.dropdown.isOpen()) {
        return;
      }
      this.dropdown.handleKeyDown(event as KeyboardEvent);
    };

    this.onRepositionBound = () => {
      this.dropdown.reposition();
    };
  }

  async start(): Promise<void> {
    if (this.started) {
      return;
    }
    this.started = true;
    await this.loadSettings();
    const capturePolicy = this.loadCapturePolicy();
    this.forms = detectForms(this.doc);
    this.doc.addEventListener("focusin", this.onFocusInBound, true);
    this.doc.addEventListener("keydown", this.onKeyDownBound, true);
    this.win?.addEventListener("scroll", this.onRepositionBound, true);
    this.win?.addEventListener("resize", this.onRepositionBound);
    this.saveCapture.attach();

    const root = this.doc.body ?? this.doc.documentElement;
    if (root) {
      this.formObserver = observeForms(
        root,
        () => {
          this.forms = detectForms(this.doc);
          void this.maybeAutofillOnPageLoad();
        },
        this.mutationDebounceMs,
      );
    }

    void capturePolicy.then(() => this.saveCapture.resumePendingCapture());

    await this.maybeAutofillOnPageLoad();

    const focused = this.doc.activeElement;
    if (isControl(focused) && !isOwnUiElement(focused)) {
      this.handleInputFocus(focused);
    }
  }

  destroy(): void {
    this.menuRevision++;
    if (this.started) {
      this.doc.removeEventListener("focusin", this.onFocusInBound, true);
      this.doc.removeEventListener("keydown", this.onKeyDownBound, true);
      this.win?.removeEventListener("scroll", this.onRepositionBound, true);
      this.win?.removeEventListener("resize", this.onRepositionBound);
      this.started = false;
    }
    this.formObserver?.disconnect();
    this.formObserver = null;
    this.saveCapture.destroy();
    this.dropdown.destroy();
    this.toast.destroy();
  }

  isDropdownOpen(): boolean {
    return this.dropdown.isOpen();
  }

  getToastMessage(): string | null {
    return this.toast.getMessage();
  }

  async handlePushMessage(
    message: Extract<
      ContentScriptPushMessage,
      { type: "content:quickFill" | "content:fillCredentials" }
    >,
  ): Promise<boolean> {
    if (this.cardAnchor) {
      this.dismissCardMenu();
    }
    this.forms = detectForms(this.doc);

    if (message.type === "content:quickFill") {
      await this.handleQuickFill();
      return false;
    }

    return this.handleFillCredentialsMessage(message);
  }

  private async loadSettings(): Promise<void> {
    try {
      const res = await this.sendRuntimeMessage({ type: "vault:getSettings" });
      if (res.ok) {
        this.settings = res.result;
      }
    } catch {
    }
  }

  private async loadCapturePolicy(): Promise<void> {
    try {
      const res = await this.sendRuntimeMessage({ type: "vault:getCapturePolicy" });
      this.captureAllowedHere = res.ok && res.result.allowed === true;
    } catch {
      this.captureAllowedHere = false;
    }
  }

  private currentUri(): string {
    const href = this.doc.location?.href;
    if (href) {
      return href;
    }
    return this.doc.location?.origin ?? "";
  }

  private resolveTargetFormAndInput(): {
    form: DetectedForm | null;
    anchor: HTMLInputElement | null;
  } {
    const activeEl = this.doc.activeElement;
    if (activeEl instanceof HTMLInputElement) {
      const form = findFormForInput(activeEl, this.forms);
      if (form) {
        return { form, anchor: activeEl };
      }
    }
    if (this.activeInput) {
      const form = findFormForInput(this.activeInput, this.forms);
      if (form) {
        return { form, anchor: this.activeInput };
      }
    }
    const firstForm = this.forms.find((f) => f.kind !== "totpStep") ?? this.forms[0] ?? null;
    const anchor =
      firstForm?.usernameField ?? firstForm?.passwordField ?? firstForm?.totpField ?? null;
    return { form: firstForm, anchor };
  }

  private dismissCardMenu(): void {
    this.menuRevision++;
    this.cardAnchor = null;
    this.pendingCard = null;
    this.dropdown.close();
  }

  private handleInputFocus(input: CardControl): void {
    if (input === this.pendingCard) {
      return;
    }
    if (this.cardAnchor) {
      this.dismissCardMenu();
    }
    if (this.settings.showInlineMenu && cardField(input)) {
      this.dropdown.close();
      this.cardAnchor = input;
      void this.openDropdownForAnchor(input).catch(() => {});
      return;
    }
    if (!(input instanceof HTMLInputElement)) {
      return;
    }
    this.forms = detectForms(this.doc);
    const form = findFormForInput(input, this.forms);
    if (!form) {
      return;
    }
    this.activeInput = input;
    if (!this.settings.showInlineMenu) {
      return;
    }
    if (
      input !== form.usernameField &&
      input !== form.passwordField &&
      input !== form.totpField
    ) {
      return;
    }
    void this.openDropdownForAnchor(input);
  }

  private menuItemsFor(
    anchor: HTMLInputElement,
    items: VaultItemSummary[],
  ): VaultItemSummary[] {
    const totpOnly = this.isTotpAnchor(anchor);
    return items.filter((item) => item.cipherType === "login" && (!totpOnly || item.hasTotp));
  }

  private isTotpAnchor(anchor: HTMLInputElement | null): anchor is HTMLInputElement {
    if (!anchor) {
      return false;
    }
    return findFormForInput(anchor, this.forms)?.totpField === anchor;
  }

  private async openDropdownForAnchor(
    anchor: CardControl,
    ignoreActiveCheck = false,
  ): Promise<void> {
    const revision = ++this.menuRevision;
    const statusRes = await this.sendRuntimeMessage({ type: "vault:getStatus" });
    if (!statusRes.ok || this.menuRevision !== revision) {
      return;
    }
    const status = statusRes.result;
    if (
      !ignoreActiveCheck &&
      this.doc.activeElement &&
      this.doc.activeElement !== anchor &&
      this.started
    ) {
      return;
    }
    if (status.status === "locked") {
      this.dropdown.openLocked(
        anchor,
        status.canUnlockWithBiometrics || status.transport === "native" ? "biometrics" : "wasm",
      );
      return;
    }
    if (status.status === "signedOut") {
      this.dropdown.openLocked(anchor, "signedOut");
      return;
    }

    if (anchor === this.cardAnchor) {
      const field = cardField(anchor);
      if (field && this.doc.activeElement === anchor) {
        await this.openCards(anchor, field, revision);
      }
      return;
    }
    if (!(anchor instanceof HTMLInputElement)) {
      return;
    }
    const listRes = await this.sendRuntimeMessage({
      type: "vault:listItemsForUri",
      uri: this.currentUri(),
    });
    if (!listRes.ok || this.menuRevision !== revision) {
      return;
    }
    const loginItems = this.menuItemsFor(anchor, listRes.result.items);
    if (loginItems.length > 0) {
      this.dropdown.openForItems(anchor, loginItems);
    } else {
      this.dropdown.close();
    }
  }

  private async openCards(anchor: CardControl, field: CardField, revision: number): Promise<void> {
    const current = () => {
      const target = cardField(anchor);
      return this.started && this.menuRevision === revision && this.doc.activeElement === anchor &&
        anchor.ownerDocument === this.doc && target?.id === field.id && target.kind === field.kind;
    };
    const list = await this.sendRuntimeMessage({ type: "vault:inlineCards", anchor: field });
    if (!list.ok || !list.result || !current()) {
      return;
    }
    const { cards, menu } = list.result;
    this.dropdown.openForCards(anchor, cards, (index) => {
      if (!current()) {
        return;
      }
      this.pendingCard = anchor;
      void this.selectCard(menu, index, revision);
    });
  }

  private async selectCard(menu: string, index: number, revision: number): Promise<void> {
    try {
      const reply = await this.sendRuntimeMessage({ type: "vault:fillInlineCard", menu, index });
      if (this.menuRevision !== revision || !reply.ok) {
        return;
      }
      const { filled, reprompt } = reply.result;
      if (reprompt) {
        this.toast.show(repromptNotice);
      } else if (filled) {
        this.toast.show(`Filled ${filled} ${filled === 1 ? "field" : "fields"}`);
      }
    } catch {
    } finally {
      if (this.menuRevision === revision) {
        this.pendingCard = null;
      }
    }
  }

  private async unlockWithBiometricsAndRefresh(): Promise<void> {
    const unlockRes = await this.sendRuntimeMessage({
      type: "vault:unlockWithBiometrics",
      reason: "Unlock Real Coffee to autofill credentials",
    });
    if (!unlockRes.ok || unlockRes.result.status !== "unlocked") {
      this.toast.show("Biometric unlock failed");
      return;
    }
    const anchor = this.cardAnchor ?? this.resolveTargetFormAndInput().anchor;
    if (anchor) {
      await this.openDropdownForAnchor(anchor, true);
    }
  }

  private async handBackQuickFill(): Promise<boolean> {
    try {
      const res = await this.sendRuntimeMessage({ type: "vault:requestQuickFill" });
      return res.ok;
    } catch {
      return false;
    }
  }

  private async handleQuickFill(): Promise<void> {
    await this.loadSettings();
    let statusRes = await this.sendRuntimeMessage({ type: "vault:getStatus" });
    if (!statusRes.ok) {
      return;
    }

    let status: VaultStatus = statusRes.result;
    const { form, anchor } = this.resolveTargetFormAndInput();

    if (status.status === "locked") {
      if (status.canUnlockWithBiometrics || status.transport === "native") {
        const unlockRes = await this.sendRuntimeMessage({
          type: "vault:unlockWithBiometrics",
          reason: "Unlock Real Coffee to autofill credentials",
        });
        if (!unlockRes.ok || unlockRes.result.status !== "unlocked") {
          if (anchor) {
            this.dropdown.openLocked(anchor, "biometrics");
          } else {
            this.toast.show("Biometric unlock cancelled");
          }
          return;
        }
        status = unlockRes.result;
        if (await this.handBackQuickFill()) {
          return;
        }
      } else {
        if (anchor) {
          this.dropdown.openLocked(anchor, "wasm");
        } else {
          this.toast.show("Unlock from the Real Coffee toolbar icon");
        }
        return;
      }
    }

    if (status.status === "signedOut") {
      if (anchor) {
        this.dropdown.openLocked(anchor, "signedOut");
      } else {
        this.toast.show("Sign in from the Real Coffee toolbar icon");
      }
      return;
    }

    const listRes = await this.sendRuntimeMessage({
      type: "vault:listItemsForUri",
      uri: this.currentUri(),
    });
    if (!listRes.ok) {
      return;
    }

    const loginItems = listRes.result.items.filter((item) => item.cipherType === "login");
    if (loginItems.length === 0) {
      this.toast.show("No matching logins for this site");
      return;
    }

    if (loginItems.length === 1 && loginItems[0]) {
      await this.fillByItemId(loginItems[0].id, form, anchor, null, true);
      return;
    }

    if (anchor) {
      this.dropdown.openForItems(anchor, this.menuItemsFor(anchor, loginItems));
      return;
    }

    if (loginItems[0]) {
      await this.fillByItemId(loginItems[0].id, form, null, null, true);
    }
  }

  private async handleFillCredentialsMessage(
    message: Extract<ContentScriptPushMessage, { type: "content:fillCredentials" }>,
  ): Promise<boolean> {
    const { form, anchor } = this.resolveTargetFormAndInput();
    if (message.username === undefined && message.password === undefined) {
      return this.fillByItemId(message.itemId, form, anchor, message.totp ?? null, true);
    }

    const filled = fillCredentials({
      form,
      focusedInput: anchor,
      username: message.username,
      password: message.password,
      totp: message.totp,
    });

    if (typeof message.totp === "string" && message.totp.length > 0) {
      await copyTotpAndToast(
        { sendRuntimeMessage: this.sendRuntimeMessage, toast: this.toast },
        message.totp,
      );
    }
    return filled.filledUsername || filled.filledPassword || filled.filledTotp;
  }

  private async selectAndFillItem(summary: VaultItemSummary): Promise<void> {
    const anchor = this.dropdown.getAnchor() ?? this.activeInput;
    const form = anchor ? findFormForInput(anchor, this.forms) : this.resolveTargetFormAndInput().form;
    await this.fillByItemId(summary.id, form, anchor, null, true, this.isTotpAnchor(anchor));
  }

  private async fillByItemId(
    itemId: string,
    form: DetectedForm | null,
    anchor: HTMLInputElement | null,
    providedTotp: string | null = null,
    userInitiated = false,
    totpOnly = false,
  ): Promise<boolean> {
    const itemRes = await this.sendRuntimeMessage({
      type: "vault:getItem",
      id: itemId,
      recordUsage: true,
      ...(userInitiated ? { userInitiated: true } : {}),
    });
    if (!itemRes.ok || isRepromptSummary(itemRes.result.item)) {
      if (!itemRes.ok && itemRes.error.code !== "repromptRequired") {
        return false;
      }
      this.toast.show(repromptNotice);
      return false;
    }
    if (totpOnly && anchor) {
      return fillTotpField({ sendRuntimeMessage: this.sendRuntimeMessage }, anchor, itemId);
    }
    const result = await fillVaultItem(
      { sendRuntimeMessage: this.sendRuntimeMessage, toast: this.toast },
      form,
      itemRes.result.item,
      { focusedInput: anchor, providedTotp },
    );
    return result.filledUsername || result.filledPassword || result.filledTotp;
  }

  private async maybeAutofillOnPageLoad(): Promise<void> {
    if (this.autofilledOnLoad || !this.settings.autofillOnPageLoad || this.forms.length === 0) {
      return;
    }
    const targetForm = this.forms.find((f) => f.passwordField !== null);
    if (!targetForm) {
      return;
    }
    const statusRes = await this.sendRuntimeMessage({ type: "vault:getStatus" });
    if (!statusRes.ok || statusRes.result.status !== "unlocked") {
      return;
    }
    const listRes = await this.sendRuntimeMessage({
      type: "vault:listItemsForUri",
      uri: this.currentUri(),
    });
    if (!listRes.ok) {
      return;
    }
    const loginItems = listRes.result.items.filter(
      (item) => item.cipherType === "login" && item.reprompt !== 1,
    );
    if (loginItems.length === 1 && loginItems[0]) {
      this.autofilledOnLoad = true;
      await this.fillByItemId(loginItems[0].id, targetForm, targetForm.usernameField);
    }
  }
}
