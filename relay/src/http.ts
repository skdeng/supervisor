import type { IncomingMessage, ServerResponse } from "node:http";

export type ErrorCode =
  | "bad_request"
  | "unauthorized"
  | "clock_skew"
  | "not_found"
  | "conflict"
  | "too_large"
  | "expired"
  | "not_confirmed"
  | "rate_limited"
  | "unavailable";

const ERROR_STATUS: Record<ErrorCode, number> = {
  bad_request: 400,
  unauthorized: 401,
  clock_skew: 401,
  not_confirmed: 403,
  not_found: 404,
  conflict: 409,
  expired: 410,
  too_large: 413,
  rate_limited: 429,
  unavailable: 503,
};

/** What a handler answers: a status and, for the routes that carry one, a JSON body. */
export interface Reply {
  status: number;
  body?: unknown;
}

export const noContent: Reply = { status: 204 };

export function ok(body: unknown): Reply {
  return { status: 200, body };
}

/** An error reply. Its body is the code alone, so nothing the request carried comes back. */
export function fail(code: ErrorCode): Reply {
  return { status: ERROR_STATUS[code], body: { error: code } };
}

/** How far past the limit an upload may run before the connection is cut instead of drained. */
const DRAIN_ALLOWANCE = 4 * 1024 * 1024;

/** The body length a request declares, or null when it declares none. */
export function declaredLength(req: IncomingMessage): number | null {
  const header = req.headers["content-length"];
  return typeof header === "string" && /^[0-9]{1,15}$/.test(header) ? Number(header) : null;
}

/**
 * Lets the rest of a body that was refused unread run out, up to `limit` plus
 * `DRAIN_ALLOWANCE`, and cuts the connection past that. Without it a client that declared a
 * huge body could stream all of it to a reply it has already been given.
 */
export function discardBody(req: IncomingMessage, limit: number): void {
  let size = 0;
  req.on("data", (chunk: Buffer) => {
    size += chunk.length;
    if (size > limit + DRAIN_ALLOWANCE) req.destroy();
  });
  req.on("error", () => {});
}

/**
 * Reads a request body of at most `limit` bytes; a longer one resolves null. Nothing past the
 * limit is buffered. A body that runs on is read and discarded to its end, so the 413 reaches
 * a client that is still uploading instead of meeting a reset, and one that runs on past
 * `DRAIN_ALLOWANCE` more is cut off.
 */
export function readBody(req: IncomingMessage, limit: number): Promise<Buffer | null> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let size = 0;
    req.on("data", (chunk: Buffer) => {
      size += chunk.length;
      if (size <= limit) {
        chunks.push(chunk);
        return;
      }
      chunks.length = 0;
      if (size > limit + DRAIN_ALLOWANCE) {
        req.destroy();
        resolve(null);
      }
    });
    req.on("end", () => resolve(size > limit ? null : Buffer.concat(chunks, size)));
    req.on("error", reject);
    // A connection that closes before the body ends, or that the server cuts for taking too
    // long, rejects here once; after the body has been read this is a no-op.
    req.on("close", () => reject(new Error("closed")));
  });
}

export function send(res: ServerResponse, reply: Reply): void {
  const headers: Record<string, string> = { "cache-control": "no-store" };
  if (reply.body === undefined) {
    res.writeHead(reply.status, headers);
    res.end();
    return;
  }
  const payload = Buffer.from(JSON.stringify(reply.body), "utf8");
  headers["content-type"] = "application/json; charset=utf-8";
  headers["content-length"] = String(payload.length);
  res.writeHead(reply.status, headers);
  res.end(payload);
}
