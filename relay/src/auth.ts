import { createHash, createPublicKey, timingSafeEqual, verify } from "node:crypto";
import type { IncomingHttpHeaders } from "node:http";

export type Role = "mac" | "phone";

/** How far a request's time may sit from the relay's clock, in seconds. */
export const CLOCK_ALLOWANCE_SECONDS = 300;

const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
const NONCE = /^[A-Za-z0-9_-]{16,64}$/;
// A decimal integer without a sign, leading zeros, or an exponent, so the header text is the
// exact text that was signed.
const TIME = /^(?:0|[1-9][0-9]{0,11})$/;
const STANDARD_BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;
// 32 bytes in unpadded base64url.
const ENROLLMENT_TOKEN = /^[A-Za-z0-9_-]{43}$/;

export function sha256Hex(data: Uint8Array | string): string {
  return createHash("sha256").update(data).digest("hex");
}

/**
 * Compares two secrets in time that does not depend on where they differ or how long they
 * are: both sides are reduced to fixed-length digests first, since `timingSafeEqual` needs
 * equal lengths.
 */
export function safeEqual(a: string, b: string): boolean {
  const left = createHash("sha256").update(a).digest();
  const right = createHash("sha256").update(b).digest();
  return timingSafeEqual(left, right);
}

/** The token of an `Authorization: Bearer <token>` header, or null for anything else. */
export function bearerToken(header: string | undefined): string | null {
  if (typeof header !== "string") return null;
  const match = /^Bearer ([^\s]+)$/i.exec(header);
  return match?.[1] ?? null;
}

/**
 * The hex SHA-256 of the bytes an enrollment token encodes. The phone presents the token as
 * base64url; the Mac registered the hash of the decoded bytes. Null for anything that is not
 * the canonical base64url of 32 bytes, which no pairing's token can be.
 */
export function enrollmentTokenHash(token: string): string | null {
  if (!ENROLLMENT_TOKEN.test(token)) return null;
  const bytes = Buffer.from(token, "base64url");
  if (bytes.length !== 32 || bytes.toString("base64url") !== token) return null;
  return sha256Hex(bytes);
}

/** The signed bytes: seven lines joined by a line feed. */
export function canonical(
  method: string,
  path: string,
  body: Uint8Array,
  time: string,
  nonce: string,
  role: Role,
): Buffer {
  const lines = ["SVR1", method, path, sha256Hex(body), time, nonce, role];
  return Buffer.from(lines.join("\n"), "utf8");
}

/**
 * The bytes a request's signature must cover, or null when any line of them could carry a line
 * feed. A line feed inside the path or the nonce would let two different requests produce the
 * same seven lines. Node's parser rejects it in the method and the target, and the header
 * patterns reject it in the rest; this is the check that does not depend on either.
 */
export function signedMessage(
  method: string,
  path: string,
  body: Uint8Array,
  headers: SignedHeaders,
): Buffer | null {
  for (const line of [method, path, headers.time, headers.nonce, headers.role]) {
    if (line.includes("\n")) return null;
  }
  return canonical(method, path, body, headers.time, headers.nonce, headers.role);
}

/** Verifies an Ed25519 signature against a raw 32-byte public key. */
export function verifySignature(
  publicKey: Uint8Array,
  message: Uint8Array,
  signature: Uint8Array,
): boolean {
  if (publicKey.length !== 32 || signature.length !== 64) return false;
  try {
    const key = createPublicKey({
      key: Buffer.concat([ED25519_SPKI_PREFIX, publicKey]),
      format: "der",
      type: "spki",
    });
    return verify(null, message, key, signature);
  } catch {
    return false;
  }
}

/** The `X-SV-Time` header as it was signed, or null when it is absent or not a plain decimal integer. */
export function readTime(headers: IncomingHttpHeaders): string | null {
  const time = headers["x-sv-time"];
  return typeof time === "string" && TIME.test(time) ? time : null;
}

export interface SignedHeaders {
  role: Role;
  time: string;
  nonce: string;
  signature: Buffer;
}

/** The four `X-SV-*` headers, or null when any is missing or malformed. */
export function readSignedHeaders(headers: IncomingHttpHeaders): SignedHeaders | null {
  const role = headers["x-sv-role"];
  const time = headers["x-sv-time"];
  const nonce = headers["x-sv-nonce"];
  const signature = headers["x-sv-signature"];
  if (role !== "mac" && role !== "phone") return null;
  if (typeof time !== "string" || !TIME.test(time)) return null;
  if (typeof nonce !== "string" || !NONCE.test(nonce)) return null;
  if (typeof signature !== "string" || !STANDARD_BASE64.test(signature)) return null;
  const bytes = Buffer.from(signature, "base64");
  if (bytes.length !== 64 || bytes.toString("base64") !== signature) return null;
  return { role, time, nonce, signature: bytes };
}

/** Whether a request's time, in seconds, is within the allowance of the clock, in milliseconds. */
export function withinClockAllowance(time: string, nowMs: number): boolean {
  return Math.abs(Number(time) - Math.floor(nowMs / 1000)) <= CLOCK_ALLOWANCE_SECONDS;
}
