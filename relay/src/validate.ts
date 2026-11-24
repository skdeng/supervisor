const STANDARD_BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;

export const ID_PATTERN = "[A-Za-z0-9_-]{16,64}";
export const UUID_PATTERN = "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}";
export const ID = new RegExp(`^${ID_PATTERN}$`);
export const UUID = new RegExp(`^${UUID_PATTERN}$`);
export const SHA256_HEX = /^[0-9a-f]{64}$/;
// Apple's push tokens are variable-length byte strings written as hex.
const PUSH_TOKEN = /^(?:[0-9a-fA-F]{2}){16,100}$/;

export const MAX_COUNT = 999;

export type JsonObject = Record<string, unknown>;

export function parseJsonObject(raw: Uint8Array): JsonObject | null {
  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw));
  } catch {
    return null;
  }
  return typeof value === "object" && value !== null && !Array.isArray(value)
    ? (value as JsonObject)
    : null;
}

export type Decoded =
  | { ok: true; bytes: Buffer }
  | { ok: false; reason: "invalid" | "too_large" };

/**
 * Decodes canonical standard base64 into between `min` and `max` bytes. The decoded size is
 * computed from the text first, so an oversized frame is refused without being decoded.
 */
export function decodeBase64(value: unknown, min: number, max: number): Decoded {
  if (typeof value !== "string" || value.length % 4 !== 0 || !STANDARD_BASE64.test(value)) {
    return { ok: false, reason: "invalid" };
  }
  const padding = value.endsWith("==") ? 2 : value.endsWith("=") ? 1 : 0;
  const size = (value.length / 4) * 3 - padding;
  if (size > max) return { ok: false, reason: "too_large" };
  if (size < min) return { ok: false, reason: "invalid" };
  const bytes = Buffer.from(value, "base64");
  // Re-encoding rejects non-zero trailing bits, so each byte string has one spelling.
  if (bytes.toString("base64") !== value) return { ok: false, reason: "invalid" };
  return { ok: true, bytes };
}

export function isCount(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= MAX_COUNT;
}

export function isRevision(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

/** A push token as lowercase hex; undefined when it is not one. */
export function pushToken(value: unknown): string | undefined {
  return typeof value === "string" && PUSH_TOKEN.test(value) ? value.toLowerCase() : undefined;
}
