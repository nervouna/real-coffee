export interface RectLike {
  top: number;
  left: number;
  right: number;
  bottom: number;
  width: number;
  height: number;
}

export class MockEvent {
  readonly type: string;
  readonly bubbles: boolean;
  readonly cancelable: boolean;
  readonly composed: boolean;
  target: unknown = null;
  currentTarget: unknown = null;
  defaultPrevented = false;
  propagationStopped = false;
  readonly isTrusted: boolean;

  constructor(
    type: string,
    init: { bubbles?: boolean; cancelable?: boolean; composed?: boolean; isTrusted?: boolean } = {},
  ) {
    this.type = type;
    this.isTrusted = Boolean(init.isTrusted);
    this.bubbles = Boolean(init.bubbles);
    this.cancelable = Boolean(init.cancelable);
    this.composed = Boolean(init.composed);
  }

  preventDefault(): void {
    this.defaultPrevented = true;
  }

  stopPropagation(): void {
    this.propagationStopped = true;
  }
}

export class MockKeyboardEvent extends MockEvent {
  readonly key: string;
  readonly code: string;
  readonly shiftKey: boolean;
  readonly ctrlKey: boolean;
  readonly metaKey: boolean;
  readonly altKey: boolean;

  constructor(
    type: string,
    init: {
      key?: string;
      code?: string;
      bubbles?: boolean;
      cancelable?: boolean;
      composed?: boolean;
      isTrusted?: boolean;
      shiftKey?: boolean;
      ctrlKey?: boolean;
      metaKey?: boolean;
      altKey?: boolean;
    } = {},
  ) {
    super(type, init);
    this.key = init.key ?? "";
    this.code = init.code ?? "";
    this.shiftKey = Boolean(init.shiftKey);
    this.ctrlKey = Boolean(init.ctrlKey);
    this.metaKey = Boolean(init.metaKey);
    this.altKey = Boolean(init.altKey);
  }
}

type ListenerEntry = {
  fn: (event: MockEvent) => void;
  capture: boolean;
};

export class MockStyle {
  private readonly props = new Map<string, string>();
  private readonly priorities = new Map<string, string>();
  display = "";
  visibility = "";
  opacity = "";
  position = "";
  top = "";
  left = "";
  width = "";
  minWidth = "";
  zIndex = "";
  pointerEvents = "";
  transform = "";

  setProperty(name: string, value: string, priority = ""): void {
    this.props.set(name, value);
    this.priorities.set(name, priority);
    const camel = name.replace(/-([a-z])/g, (_m, c: string) => c.toUpperCase());
    (this as unknown as Record<string, string>)[camel] = value;
  }

  getPropertyValue(name: string): string {
    const stored = this.props.get(name);
    if (stored !== undefined) {
      return stored;
    }
    const camel = name.replace(/-([a-z])/g, (_m, c: string) => c.toUpperCase());
    const direct = (this as unknown as Record<string, unknown>)[camel];
    return typeof direct === "string" ? direct : "";
  }

  getPropertyPriority(name: string): string {
    return this.priorities.get(name) ?? "";
  }
}

export class MockClassList {
  private readonly classes = new Set<string>();

  add(...tokens: string[]): void {
    for (const token of tokens) {
      if (token) {
        this.classes.add(token);
      }
    }
  }

  remove(...tokens: string[]): void {
    for (const token of tokens) {
      this.classes.delete(token);
    }
  }

  toggle(token: string, force?: boolean): boolean {
    if (force === true) {
      this.classes.add(token);
      return true;
    }
    if (force === false) {
      this.classes.delete(token);
      return false;
    }
    if (this.classes.has(token)) {
      this.classes.delete(token);
      return false;
    }
    this.classes.add(token);
    return true;
  }

  contains(token: string): boolean {
    return this.classes.has(token);
  }

  toArray(): string[] {
    return [...this.classes];
  }
}

export class MockNode {
  parentNode: MockNode | null = null;
  childNodes: MockNode[] = [];
  ownerDocument: MockDocument | null = null;
  private readonly listeners = new Map<string, ListenerEntry[]>();

  get parentElement(): MockElement | null {
    return this.parentNode instanceof MockElement ? this.parentNode : null;
  }

  get isConnected(): boolean {
    let cur: MockNode | null = this;
    while (cur) {
      if (cur === this.ownerDocument || cur === this.ownerDocument?.documentElement) {
        return true;
      }
      if (cur instanceof MockShadowRoot) {
        return cur.host.isConnected;
      }
      cur = cur.parentNode;
    }
    return false;
  }

  get firstChild(): MockNode | null {
    return this.childNodes[0] ?? null;
  }

  appendChild<T extends MockNode>(child: T): T {
    if (child.parentNode) {
      child.parentNode.removeChild(child);
    }
    child.parentNode = this;
    child.ownerDocument = this.ownerDocument;
    this.propagateDocument(child, this.ownerDocument);
    this.childNodes.push(child);
    this.ownerDocument?._notifyMutation([{ type: "childList", target: this, addedNodes: [child], removedNodes: [] }]);
    return child;
  }

  removeChild<T extends MockNode>(child: T): T {
    const idx = this.childNodes.indexOf(child);
    if (idx !== -1) {
      this.childNodes.splice(idx, 1);
      child.parentNode = null;
      this.ownerDocument?._notifyMutation([{ type: "childList", target: this, addedNodes: [], removedNodes: [child] }]);
    }
    return child;
  }

  remove(): void {
    this.parentNode?.removeChild(this);
  }

  replaceChildren(...nodes: MockNode[]): void {
    const old = [...this.childNodes];
    for (const child of old) {
      child.parentNode = null;
    }
    this.childNodes = [];
    for (const node of nodes) {
      this.appendChild(node);
    }
  }

  private propagateDocument(node: MockNode, doc: MockDocument | null): void {
    node.ownerDocument = doc;
    for (const child of node.childNodes) {
      this.propagateDocument(child, doc);
    }
  }

  addEventListener(
    type: string,
    fn: ((event: MockEvent) => void) | { handleEvent(event: MockEvent): void },
    options?: boolean | { capture?: boolean },
  ): void {
    const callback = typeof fn === "function" ? fn : (e: MockEvent) => fn.handleEvent(e);
    const capture = typeof options === "boolean" ? options : Boolean(options?.capture);
    const list = this.listeners.get(type) ?? [];
    list.push({ fn: callback, capture });
    this.listeners.set(type, list);
  }

  removeEventListener(
    type: string,
    fn: (event: MockEvent) => void,
    options?: boolean | { capture?: boolean },
  ): void {
    const capture = typeof options === "boolean" ? options : Boolean(options?.capture);
    const list = this.listeners.get(type);
    if (!list) {
      return;
    }
    this.listeners.set(
      type,
      list.filter((entry) => !(entry.fn === fn && entry.capture === capture)),
    );
  }

  dispatchEvent(event: MockEvent): boolean {
    event.target = this;
    const path: MockNode[] = [];
    let cur: MockNode | null = this;
    while (cur) {
      path.unshift(cur);
      if (cur instanceof MockShadowRoot) {
        cur = event.composed ? cur.host : null;
      } else {
        cur = cur.parentNode;
      }
    }
    if (this.ownerDocument && path[0] !== this.ownerDocument && !(this instanceof MockShadowRoot)) {
      path.unshift(this.ownerDocument);
    }

    for (const node of path) {
      if (event.propagationStopped) {
        break;
      }
      event.currentTarget = node;
      const entries = node.listeners.get(event.type) ?? [];
      for (const entry of [...entries]) {
        if (entry.capture) {
          entry.fn(event);
        }
      }
    }

    for (let i = path.length - 1; i >= 0; i -= 1) {
      if (event.propagationStopped) {
        break;
      }
      const node = path[i];
      if (!node) {
        continue;
      }
      if (node !== this && !event.bubbles) {
        continue;
      }
      event.currentTarget = node;
      const entries = node.listeners.get(event.type) ?? [];
      for (const entry of [...entries]) {
        if (!entry.capture) {
          entry.fn(event);
        }
      }
    }

    return !event.defaultPrevented;
  }

  contains(other: MockNode | null): boolean {
    let cur = other;
    while (cur) {
      if (cur === this) {
        return true;
      }
      cur = cur.parentNode;
    }
    return false;
  }

  get textContent(): string {
    return this.childNodes.map((child) => child.textContent).join("");
  }

  set textContent(value: string) {
    const textNode = new MockTextNode(value);
    textNode.ownerDocument = this.ownerDocument;
    this.replaceChildren(textNode);
  }
}

export class MockTextNode extends MockNode {
  data: string;

  constructor(data: string) {
    super();
    this.data = data;
  }

  override get textContent(): string {
    return this.data;
  }

  override set textContent(value: string) {
    this.data = value;
  }
}

export class MockElement extends MockNode {
  readonly tagName: string;
  readonly attributes = new Map<string, string>();
  readonly style = new MockStyle();
  readonly classList = new MockClassList();
  readonly dataset: Record<string, string> = {};
  shadowRoot: MockShadowRoot | null = null;
  hidden = false;
  private rect: RectLike = { top: 10, left: 20, right: 220, bottom: 44, width: 200, height: 34 };

  constructor(tagName: string, doc: MockDocument | null = null) {
    super();
    this.tagName = tagName.toUpperCase();
    this.ownerDocument = doc;
  }

  get id(): string {
    return this.attributes.get("id") ?? "";
  }

  set id(val: string) {
    this.setAttribute("id", val);
  }

  get className(): string {
    return this.classList.toArray().join(" ");
  }

  set className(val: string) {
    for (const existing of this.classList.toArray()) {
      this.classList.remove(existing);
    }
    for (const token of val.split(/\s+/)) {
      if (token) {
        this.classList.add(token);
      }
    }
  }

  get children(): MockElement[] {
    return this.childNodes.filter((n): n is MockElement => n instanceof MockElement);
  }

  setRect(rect: Partial<RectLike>): void {
    const width = rect.width ?? this.rect.width;
    const height = rect.height ?? this.rect.height;
    const top = rect.top ?? this.rect.top;
    const left = rect.left ?? this.rect.left;
    this.rect = {
      top,
      left,
      width,
      height,
      right: rect.right ?? left + width,
      bottom: rect.bottom ?? top + height,
    };
  }

  getBoundingClientRect(): RectLike {
    if (this.hidden || this.style.display === "none") {
      return { top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 };
    }
    return { ...this.rect };
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase();
    this.attributes.set(key, String(value));
    if (key === "hidden") {
      this.hidden = true;
    }
    if (key === "class") {
      this.className = value;
    }
    if (key.startsWith("data-")) {
      const camel = key
        .slice(5)
        .replace(/-([a-z])/g, (_, ch: string) => ch.toUpperCase());
      this.dataset[camel] = String(value);
    }
    this.ownerDocument?._notifyMutation([
      { type: "attributes", target: this, attributeName: key, addedNodes: [], removedNodes: [] },
    ]);
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase();
    if (key === "hidden" && this.hidden && !this.attributes.has("hidden")) {
      return "";
    }
    return this.attributes.get(key) ?? null;
  }

  hasAttribute(name: string): boolean {
    const key = name.toLowerCase();
    if (key === "hidden" && this.hidden) {
      return true;
    }
    return this.attributes.has(key);
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase();
    this.attributes.delete(key);
    if (key === "hidden") {
      this.hidden = false;
    }
  }

  attachShadow(init: { mode: "open" | "closed" }): MockShadowRoot {
    const root = new MockShadowRoot(this, this.ownerDocument);
    this.shadowRoot = init.mode === "open" ? root : null;
    return root;
  }

  focus(): void {
    if (this.ownerDocument) {
      this.ownerDocument.activeElement = this;
    }
    this.dispatchEvent(new MockEvent("focus", { bubbles: false }));
    this.dispatchEvent(new MockEvent("focusin", { bubbles: true }));
  }

  blur(): void {
    if (this.ownerDocument && this.ownerDocument.activeElement === this) {
      this.ownerDocument.activeElement = this.ownerDocument.body;
    }
    this.dispatchEvent(new MockEvent("blur", { bubbles: false }));
    this.dispatchEvent(new MockEvent("focusout", { bubbles: true }));
  }

  click(): void {
    this.dispatchEvent(new MockEvent("click", { bubbles: true, cancelable: true }));
  }

  userClick(): void {
    this.dispatchEvent(
      new MockEvent("click", { bubbles: true, cancelable: true, isTrusted: true }),
    );
  }

  closest(selector: string): MockElement | null {
    let cur: MockElement | null = this;
    while (cur) {
      if (matchesSelector(cur, selector)) {
        return cur;
      }
      cur = cur.parentElement;
    }
    return null;
  }

  querySelectorAll(selector: string): MockElement[] {
    return collectMatches(this, selector);
  }

  querySelector(selector: string): MockElement | null {
    return collectMatches(this, selector)[0] ?? null;
  }
}

export class MockHTMLElement extends MockElement {}

export class MockHTMLInputElement extends MockHTMLElement {
  private internalValue = "";
  disabled = false;
  readOnly = false;

  selectionStart: number | null = 0;
  selectionEnd: number | null = 0;

  get value(): string {
    return this.internalValue;
  }

  set value(val: string) {
    this.internalValue = String(val);
    this.selectionStart = this.internalValue.length;
    this.selectionEnd = this.internalValue.length;
  }

  setSelectionRange(start: number, end: number): void {
    this.selectionStart = Math.min(start, this.internalValue.length);
    this.selectionEnd = Math.min(end, this.internalValue.length);
  }

  get type(): string {
    return (this.getAttribute("type") ?? "text").toLowerCase();
  }

  set type(val: string) {
    this.setAttribute("type", val);
  }

  get name(): string {
    return this.getAttribute("name") ?? "";
  }

  set name(val: string) {
    this.setAttribute("name", val);
  }

  get autocomplete(): string {
    return this.getAttribute("autocomplete") ?? "";
  }

  set autocomplete(val: string) {
    this.setAttribute("autocomplete", val);
  }

  get placeholder(): string {
    return this.getAttribute("placeholder") ?? "";
  }

  set placeholder(val: string) {
    this.setAttribute("placeholder", val);
  }

  get inputMode(): string {
    return this.getAttribute("inputmode") ?? "";
  }

  set inputMode(val: string) {
    this.setAttribute("inputmode", val);
  }

  get form(): MockHTMLFormElement | null {
    let cur = this.parentElement;
    while (cur) {
      if (cur instanceof MockHTMLFormElement) {
        return cur;
      }
      cur = cur.parentElement;
    }
    return null;
  }
}

export class MockHTMLSelectElement extends MockHTMLElement {
  value = "";
  disabled = false;
}

export class MockHTMLButtonElement extends MockHTMLElement {
  disabled = false;

  get type(): string {
    return (this.getAttribute("type") ?? "submit").toLowerCase();
  }

  set type(val: string) {
    this.setAttribute("type", val);
  }
}

export class MockHTMLFormElement extends MockHTMLElement {
  submit(): void {
    this.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));
  }
}

export class MockShadowRoot extends MockNode {
  readonly host: MockElement;

  constructor(host: MockElement, doc: MockDocument | null) {
    super();
    this.host = host;
    this.ownerDocument = doc;
  }

  querySelectorAll(selector: string): MockElement[] {
    return collectMatches(this, selector);
  }

  querySelector(selector: string): MockElement | null {
    return collectMatches(this, selector)[0] ?? null;
  }
}

export interface MockMutationRecord {
  type: "childList" | "attributes";
  target: MockNode;
  attributeName?: string;
  addedNodes: MockNode[];
  removedNodes: MockNode[];
}

type MutationCallback = (mutations: MockMutationRecord[]) => void;

export class MockMutationObserver {
  private readonly callback: MutationCallback;
  private observedDocs = new Set<MockDocument>();
  private queued: MockMutationRecord[] = [];
  private scheduled = false;

  constructor(callback: MutationCallback) {
    this.callback = callback;
  }

  observe(target: MockNode): void {
    const doc = target instanceof MockDocument ? target : target.ownerDocument;
    if (doc) {
      this.observedDocs.add(doc);
      doc._registerObserver(this);
    }
  }

  disconnect(): void {
    for (const doc of this.observedDocs) {
      doc._unregisterObserver(this);
    }
    this.observedDocs.clear();
    this.queued = [];
    this.scheduled = false;
  }

  _enqueue(records: MockMutationRecord[]): void {
    this.queued.push(...records);
    if (!this.scheduled) {
      this.scheduled = true;
      queueMicrotask(() => {
        this.scheduled = false;
        if (this.queued.length > 0 && this.observedDocs.size > 0) {
          const batch = this.queued.splice(0, this.queued.length);
          this.callback(batch);
        }
      });
    }
  }
}

export class MockDocument extends MockNode {
  readonly documentElement: MockElement;
  readonly body: MockElement;
  readonly location = {
    href: "https://app.example.com/login",
    origin: "https://app.example.com",
    hostname: "app.example.com",
  };
  title = "Example Login";
  activeElement: MockElement | null = null;
  private readonly observers = new Set<MockMutationObserver>();

  constructor() {
    super();
    this.ownerDocument = this;
    this.documentElement = new MockElement("html", this);
    this.body = new MockElement("body", this);
    this.documentElement.appendChild(this.body);
    this.appendChild(this.documentElement);
    this.activeElement = this.body;
  }

  createElementNS(_namespace: string, tagName: string): MockElement {
    return new MockElement(tagName, this);
  }

  createElement(tagName: string): MockElement {
    const lower = tagName.toLowerCase();
    if (lower === "input" || lower === "textarea") {
      return new MockHTMLInputElement(lower, this);
    }
    if (lower === "select") {
      return new MockHTMLSelectElement("select", this);
    }
    if (lower === "form") {
      return new MockHTMLFormElement("form", this);
    }
    if (lower === "button") {
      return new MockHTMLButtonElement("button", this);
    }
    return new MockHTMLElement(lower, this);
  }

  createTextNode(data: string): MockTextNode {
    const node = new MockTextNode(data);
    node.ownerDocument = this;
    return node;
  }

  querySelectorAll(selector: string): MockElement[] {
    return collectMatches(this.documentElement, selector);
  }

  querySelector(selector: string): MockElement | null {
    return collectMatches(this.documentElement, selector)[0] ?? null;
  }

  _registerObserver(observer: MockMutationObserver): void {
    this.observers.add(observer);
  }

  _unregisterObserver(observer: MockMutationObserver): void {
    this.observers.delete(observer);
  }

  _notifyMutation(records: MockMutationRecord[]): void {
    for (const observer of this.observers) {
      observer._enqueue(records);
    }
  }
}

function matchesSingleSelector(el: MockElement, selector: string): boolean {
  const trimmed = selector.trim();
  if (!trimmed) {
    return false;
  }
  const attrMatches = [...trimmed.matchAll(/\[([^\]=]+)(?:="([^"]*)")?\]/g)];
  let base = trimmed.replace(/\[[^\]]+\]/g, "");
  let idFilter: string | null = null;
  const idMatch = base.match(/#([A-Za-z0-9_-]+)/);
  if (idMatch?.[1]) {
    idFilter = idMatch[1];
    base = base.replace(/#[A-Za-z0-9_-]+/, "");
  }
  const classMatches = [...base.matchAll(/\.([A-Za-z0-9_-]+)/g)].map((m) => m[1] ?? "");
  const tag = base.replace(/\.[A-Za-z0-9_-]+/g, "").trim().toUpperCase();

  if (tag && el.tagName !== tag) {
    return false;
  }
  if (idFilter && el.id !== idFilter) {
    return false;
  }
  for (const cls of classMatches) {
    if (cls && !el.classList.contains(cls)) {
      return false;
    }
  }
  for (const attr of attrMatches) {
    const name = attr[1]?.trim() ?? "";
    const expected = attr[2];
    if (expected === undefined) {
      if (!el.hasAttribute(name)) {
        return false;
      }
    } else if (el.getAttribute(name) !== expected) {
      return false;
    }
  }
  return true;
}

function matchesSelector(el: MockElement, selector: string): boolean {
  return selector.split(",").some((part) => matchesSingleSelector(el, part));
}

function collectMatches(root: MockNode, selector: string): MockElement[] {
  const results: MockElement[] = [];
  const visit = (node: MockNode): void => {
    for (const child of node.childNodes) {
      if (child instanceof MockElement) {
        if (matchesSelector(child, selector)) {
          results.push(child);
        }
        visit(child);
      }
    }
  };
  visit(root);
  return results;
}

export function installDomGlobals(): () => void {
  const g = globalThis as Record<string, unknown>;
  const prev = {
    Event: g.Event,
    KeyboardEvent: g.KeyboardEvent,
    Node: g.Node,
    Element: g.Element,
    HTMLElement: g.HTMLElement,
    HTMLInputElement: g.HTMLInputElement,
    HTMLFormElement: g.HTMLFormElement,
    HTMLButtonElement: g.HTMLButtonElement,
    MutationObserver: g.MutationObserver,
    getComputedStyle: g.getComputedStyle,
  };

  g.Event = MockEvent;
  g.KeyboardEvent = MockKeyboardEvent;
  g.Node = MockNode;
  g.Element = MockElement;
  g.HTMLElement = MockHTMLElement;
  g.HTMLInputElement = MockHTMLInputElement;
  g.HTMLFormElement = MockHTMLFormElement;
  g.HTMLButtonElement = MockHTMLButtonElement;
  g.MutationObserver = MockMutationObserver;
  g.getComputedStyle = (el: MockElement) => ({
    display: el.style.display || "block",
    visibility: el.style.visibility || "visible",
    opacity: el.style.opacity || "1",
    pointerEvents: el.style.pointerEvents || "auto",
  });

  return () => {
    g.Event = prev.Event;
    g.KeyboardEvent = prev.KeyboardEvent;
    g.Node = prev.Node;
    g.Element = prev.Element;
    g.HTMLElement = prev.HTMLElement;
    g.HTMLInputElement = prev.HTMLInputElement;
    g.HTMLFormElement = prev.HTMLFormElement;
    g.HTMLButtonElement = prev.HTMLButtonElement;
    g.MutationObserver = prev.MutationObserver;
    g.getComputedStyle = prev.getComputedStyle;
  };
}

export function userClick(target: unknown): void {
  (target as MockElement).userClick();
}
