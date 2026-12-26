export type DetectedFieldKind = "username" | "password" | "totp";

const TOTP_TEXT_RE =
  /\b(totp|otp|2fa|mfa|two.?factor|verification.?code|auth.?code|passcode|pin.?code|one.?time.?(?:code|pass(?:word|code)?|pin))\b/i;
const USERNAME_TEXT_RE =
  /\b(user(?:name|id|_name|_id)?|e-?mail|login(?:_?id)?|account|identifier|sign.?in|handle)\b/i;
const CAPTCHA_TEXT_RE = /\b(captcha|recaptcha|turnstile|hcaptcha)\b/i;

export function separatorFolded(text: string): string {
  return text.replace(/_/g, " ");
}

function usernameWordFollowsCode(identifier: string): boolean {
  const folded = separatorFolded(identifier);
  const codeWords = new RegExp(TOTP_TEXT_RE.source, "gi");
  let codeEnd = -1;
  for (const match of folded.matchAll(codeWords)) {
    codeEnd = match.index + match[0].length;
  }
  return codeEnd >= 0 && USERNAME_TEXT_RE.test(folded.slice(codeEnd));
}

function matchesTotpText(input: HTMLInputElement, meta: string): boolean {
  if (TOTP_TEXT_RE.test(meta)) {
    return true;
  }
  if (!TOTP_TEXT_RE.test(separatorFolded(meta))) {
    return false;
  }
  return !(
    usernameWordFollowsCode(input.getAttribute("name") ?? "") ||
    usernameWordFollowsCode(input.id ?? "")
  );
}

export function inputMetadataText(input: HTMLInputElement): string {
  const parts = [
    input.getAttribute("name") ?? "",
    input.id ?? "",
    input.getAttribute("placeholder") ?? "",
    input.getAttribute("aria-label") ?? "",
  ];
  return parts.join(" ").trim();
}

export function autocompleteTokens(input: HTMLInputElement): string[] {
  const raw = input.getAttribute("autocomplete") ?? "";
  return raw
    .toLowerCase()
    .split(/\s+/)
    .map((t) => t.trim())
    .filter(Boolean);
}

export function authenticationHint(input: HTMLInputElement): DetectedFieldKind | "captcha" | null {
  const type = (input.getAttribute("type") ?? input.type ?? "text").toLowerCase();
  const meta = inputMetadataText(input);
  if (CAPTCHA_TEXT_RE.test(separatorFolded(meta))) {
    return "captcha";
  }

  const tokens = autocompleteTokens(input);

  if (tokens.includes("one-time-code")) {
    return "totp";
  }

  if (
    type === "password" ||
    tokens.includes("current-password") ||
    tokens.includes("new-password")
  ) {
    return "password";
  }

  if (matchesTotpText(input, meta)) {
    return "totp";
  }

  if (type === "email" || tokens.includes("username") || tokens.includes("email")) {
    return "username";
  }

  if ((type === "text" || type === "tel" || type === "") && USERNAME_TEXT_RE.test(meta)) {
    return "username";
  }

  return null;
}
