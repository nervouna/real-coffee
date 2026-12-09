export const AUTHENTICATOR_PROVIDER = "0";

const CODE_LENGTH = 6;

export function normalizeTotpCode(value: string): string {
  const digits = value.replace(/\D/g, "");
  if (digits.length === CODE_LENGTH * 2) {
    const first = digits.slice(0, CODE_LENGTH);
    if (first === digits.slice(CODE_LENGTH)) {
      return first;
    }
  }
  return digits;
}
