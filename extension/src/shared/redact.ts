const BEARER_RE = /\bBearer\s+[A-Za-z0-9\-._~+/]+=*/gi;
const JSON_SECRET_RE =
  /"(access_token|accessToken|refresh_token|refreshToken|two_factor_token|twoFactorToken|master_password|masterPassword|masterPasswordHash|user_key|userKey|key_value|keyValue|stretchedKey|wrappedUserKey|password|totp|secret|credential)"\s*:\s*"[^"]*"/gi;
const KV_SECRET_RE =
  /\b(access_token|accessToken|refresh_token|refreshToken|two_factor_token|twoFactorToken|master_password|masterPassword|masterPasswordHash|user_key|userKey|key_value|keyValue|stretchedKey|wrappedUserKey|password|totp|secret|credential)\s*([:=])\s*("[^"]*"|'[^']*'|[^\s,;]+)/gi;

export function redactSecrets(message: string, extraSecrets: readonly string[] = []): string {
  let sanitized = message;
  const sortedExtras = [...extraSecrets]
    .filter((secret) => secret.length > 0)
    .sort((a, b) => b.length - a.length);
  for (const secret of sortedExtras) {
    if (sanitized.includes(secret)) {
      sanitized = sanitized.split(secret).join("[REDACTED]");
    }
  }
  sanitized = sanitized.replace(BEARER_RE, "Bearer [REDACTED]");
  sanitized = sanitized.replace(JSON_SECRET_RE, '"$1":"[REDACTED]"');
  sanitized = sanitized.replace(KV_SECRET_RE, "$1$2[REDACTED]");
  return sanitized;
}

export function safeErrorMessage(error: unknown, extraSecrets: readonly string[] = []): string {
  const raw = error instanceof Error ? error.message : typeof error === "string" ? error : "Internal error";
  return redactSecrets(raw, extraSecrets);
}
