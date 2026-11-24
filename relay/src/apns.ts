import { createPrivateKey, createSign, type KeyObject } from "node:crypto";
import {
  connect,
  constants,
  type ClientHttp2Session,
  type ClientHttp2Stream,
  type IncomingHttpHeaders,
  type OutgoingHttpHeaders,
} from "node:http2";
import type { ContentState } from "./island.js";
import type { Logger } from "./log.js";
import type { ProviderToken, Store } from "./store.js";

/** Apple refuses a provider token refreshed more than once in 20 minutes and expires one after 60. */
export const PROVIDER_TOKEN_MAX_AGE_MS = 50 * 60 * 1000;
/** A token this young is used without asking the store, which would otherwise be read on every push. */
export const PROVIDER_TOKEN_CACHE_MS = 40 * 60 * 1000;

/** A request that has no answer by now is given up and its connection is not used again. */
export const REQUEST_TIMEOUT_MS = 5 * 1000;
/** An update that finds the phone offline is worth delivering for about this long. */
const CHANNEL_PUSH_LIFETIME_SECONDS = 60 * 60;
/** A connection that has not carried an answer for this long is replaced rather than trusted. */
const SESSION_REUSE_MS = 30 * 1000;
const MAX_RESPONSE_BYTES = 16 * 1024;

const ACTIVITY_ALERT = {
  title: { "loc-key": "WAITING_ALERT_TITLE" },
  body: { "loc-key": "WAITING_ALERT_BODY" },
};
const DEVICE_ALERT = { "title-loc-key": "WAITING_ALERT_TITLE", "loc-key": "WAITING_ALERT_BODY" };
const CHANNEL_ID = /^[A-Za-z0-9+/_=-]{1,128}$/;
const REASON = /^[A-Za-z0-9_]{1,64}$/;
const RETRYABLE = new Set([
  "ERR_HTTP2_INVALID_SESSION",
  "ERR_HTTP2_GOAWAY_SESSION",
  "ERR_HTTP2_STREAM_CANCEL",
  "ECONNRESET",
  "EPIPE",
]);

export interface ApnsConfig {
  /** The `.p8` signing key's PEM text. */
  keyPem: string;
  keyId: string;
  teamId: string;
  bundleId: string;
  /** Origin that takes pushes to a device token. */
  pushBase: string;
  /** Origin that takes pushes to a broadcast channel. */
  broadcastBase: string;
  /** Origin that creates and deletes broadcast channels. */
  manageBase: string;
  /** How long a request waits for an answer; `REQUEST_TIMEOUT_MS` unless a test shortens it. */
  requestTimeoutMs?: number;
}

/** Apple's hosts for an environment. The broadcast host defaults to the regular push host. */
export function apnsBases(
  env: "sandbox" | "production",
  broadcastHost?: string,
): Pick<ApnsConfig, "pushBase" | "broadcastBase" | "manageBase"> {
  const sandbox = env === "sandbox";
  const pushBase = sandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";
  return {
    pushBase,
    broadcastBase: broadcastHost ? `https://${broadcastHost}` : pushBase,
    manageBase: sandbox
      ? "https://api-manage-broadcast.sandbox.push.apple.com:2195"
      : "https://api-manage-broadcast.push.apple.com:2196",
  };
}

export interface PushResult {
  ok: boolean;
  /** Apple's status, or 0 when no answer arrived. */
  status: number;
  /** Apple's `reason` string, or a local error code when no answer arrived. */
  reason: string | null;
  /** From a channel creation. */
  channelId: string | null;
  /** The token the push went to is no longer valid and should be forgotten. */
  deadToken: boolean;
}

/** Pushes that reach the activity carry the `timestamp` ActivityKit orders them by, in seconds. */
export interface Apns {
  startActivity(startToken: string, channelId: string, content: ContentState, timestamp: number): Promise<PushResult>;
  updateChannel(channelId: string, content: ContentState, timestamp: number): Promise<PushResult>;
  endChannel(channelId: string, content: ContentState, timestamp: number): Promise<PushResult>;
  alert(deviceToken: string, badge: number): Promise<PushResult>;
  badge(deviceToken: string, badge: number): Promise<PushResult>;
  createChannel(): Promise<PushResult>;
  deleteChannel(channelId: string): Promise<PushResult>;
  close(): void;
}

type Exchange =
  | { status: number; headers: IncomingHttpHeaders; body: string }
  | { failure: string; retryable: boolean };

interface Held {
  session: ClientHttp2Session;
  /** When this connection last carried an answer, or when it was opened. */
  usedAt: number;
}

function base64url(text: string): string {
  return Buffer.from(text, "utf8").toString("base64url");
}

/** An ES256 JWT as Apple's provider authentication describes: header `alg` and `kid`, claims `iss` and `iat`. */
export function signProviderToken(
  key: KeyObject,
  keyId: string,
  teamId: string,
  nowMs: number,
): string {
  const header = base64url(JSON.stringify({ alg: "ES256", kid: keyId }));
  const claims = base64url(JSON.stringify({ iss: teamId, iat: Math.floor(nowMs / 1000) }));
  const signature = createSign("SHA256")
    .update(`${header}.${claims}`)
    .sign({ key, dsaEncoding: "ieee-p1363" });
  return `${header}.${claims}.${signature.toString("base64url")}`;
}

function contentState(content: ContentState): ContentState {
  return { ideas: content.ideas, signIns: content.signIns, macAsleep: content.macAsleep };
}

export function createApns(
  config: ApnsConfig,
  deps: { store: Pick<Store, "providerToken">; clock: () => number; log: Logger },
): Apns {
  const { store, clock, log } = deps;
  const key = createPrivateKey(config.keyPem);
  const bundle = config.bundleId;
  const timeoutMs = config.requestTimeoutMs ?? REQUEST_TIMEOUT_MS;
  const sessions = new Map<string, Held>();
  let cached: ProviderToken | null = null;

  function forget(origin: string, held: Held): void {
    if (sessions.get(origin) === held) sessions.delete(origin);
  }

  function sessionFor(base: string): { origin: string; held: Held } {
    const origin = new URL(base).origin;
    const existing = sessions.get(origin);
    const now = Date.now();
    if (
      existing &&
      !existing.session.closed &&
      !existing.session.destroyed &&
      now - existing.usedAt < SESSION_REUSE_MS
    ) {
      return { origin, held: existing };
    }
    existing?.session.close();
    const session = connect(origin);
    const held: Held = { session, usedAt: now };
    // An unhandled 'error' on a session would end the process.
    session.on("error", () => forget(origin, held));
    session.on("close", () => forget(origin, held));
    session.on("goaway", () => forget(origin, held));
    sessions.set(origin, held);
    return { origin, held };
  }

  function attempt(
    base: string,
    method: string,
    path: string,
    headers: OutgoingHttpHeaders,
    body: string | null,
  ): Promise<Exchange> {
    return new Promise((resolve) => {
      let origin: string;
      let held: Held;
      let stream: ClientHttp2Stream;
      try {
        ({ origin, held } = sessionFor(base));
        stream = held.session.request({ ":method": method, ":path": path, ...headers });
      } catch (error) {
        sessions.delete(new URL(base).origin);
        resolve({ failure: errorCode(error), retryable: true });
        return;
      }
      let status = 0;
      let responseHeaders: IncomingHttpHeaders = {};
      const chunks: Buffer[] = [];
      let size = 0;
      let done = false;
      const finish = (exchange: Exchange): void => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        resolve(exchange);
      };
      // A connection that did not answer is not trusted with the next push: it is dropped from
      // the map and destroyed, so the next request opens another.
      const timer = setTimeout(() => {
        forget(origin, held);
        stream.close(constants.NGHTTP2_CANCEL);
        held.session.destroy();
        finish({ failure: "timeout", retryable: false });
      }, timeoutMs);
      stream.on("response", (received) => {
        status = Number(received[":status"]);
        responseHeaders = received;
        held.usedAt = Date.now();
      });
      stream.on("data", (chunk: Buffer) => {
        if (size < MAX_RESPONSE_BYTES) {
          chunks.push(chunk);
          size += chunk.length;
        }
      });
      stream.on("end", () => {
        finish(
          status === 0
            ? { failure: "no_response", retryable: false }
            : { status, headers: responseHeaders, body: Buffer.concat(chunks).toString("utf8") },
        );
      });
      stream.on("error", (error) => {
        const code = errorCode(error);
        finish({ failure: code, retryable: status === 0 && RETRYABLE.has(code) });
      });
      stream.on("close", () => finish({ failure: "closed", retryable: status === 0 }));
      if (body === null) stream.end();
      else stream.end(body);
    });
  }

  async function exchange(
    base: string,
    method: string,
    path: string,
    headers: OutgoingHttpHeaders,
    body: string | null,
  ): Promise<Exchange> {
    const first = await attempt(base, method, path, headers, body);
    if ("failure" in first && first.retryable) return attempt(base, method, path, headers, body);
    return first;
  }

  /**
   * The provider token to sign requests with. One held in memory and younger than
   * `PROVIDER_TOKEN_CACHE_MS` is used as it is; otherwise the store is asked, which keeps one
   * token for every instance and issues a new one only when the stored one is 50 minutes old
   * or is the one Apple refused.
   */
  async function providerToken(replacing?: string): Promise<string> {
    const now = clock();
    if (cached !== null && now - cached.issuedAt < PROVIDER_TOKEN_CACHE_MS && cached.token !== replacing) {
      return cached.token;
    }
    cached = await store.providerToken({
      now,
      maxAgeMs: PROVIDER_TOKEN_MAX_AGE_MS,
      ...(replacing === undefined ? {} : { replacing }),
      issue: () => signProviderToken(key, config.keyId, config.teamId, now),
    });
    return cached.token;
  }

  async function send(
    route: string,
    base: string,
    method: string,
    path: string,
    headers: OutgoingHttpHeaders,
    body: unknown,
  ): Promise<PushResult> {
    const payload = body === undefined ? null : JSON.stringify(body);
    const withToken = (token: string): Promise<Exchange> =>
      exchange(base, method, path, { ...headers, authorization: `bearer ${token}` }, payload);

    let received: Exchange;
    try {
      const token = await providerToken();
      received = await withToken(token);
      if (isExpiredToken(received)) received = await withToken(await providerToken(token));
    } catch (error) {
      log("apns_token_failed", { route, error: errorCode(error) });
      return pushFailure("token");
    }
    const result = toResult(received);
    log("apns", { route, status: result.status, reason: result.reason });
    return result;
  }

  function channelPush(
    route: string,
    channelId: string,
    event: "update" | "end",
    content: ContentState,
    timestamp: number,
  ): Promise<PushResult> {
    const now = Math.floor(clock() / 1000);
    const aps: Record<string, unknown> = {
      timestamp,
      event,
      "content-state": contentState(content),
    };
    if (event === "end") aps["dismissal-date"] = now;
    return send(
      route,
      config.broadcastBase,
      "POST",
      `/4/broadcasts/apps/${bundle}`,
      {
        "apns-channel-id": channelId,
        "apns-push-type": "liveactivity",
        "apns-priority": event === "end" ? "10" : "5",
        "apns-expiration": String(now + CHANNEL_PUSH_LIFETIME_SECONDS),
      },
      { aps },
    );
  }

  function devicePush(
    route: string,
    deviceToken: string,
    priority: "10" | "5",
    aps: Record<string, unknown>,
    collapse: boolean,
  ): Promise<PushResult> {
    return send(
      route,
      config.pushBase,
      "POST",
      `/3/device/${deviceToken}`,
      {
        "apns-push-type": "alert",
        "apns-topic": bundle,
        "apns-priority": priority,
        // Only the alert collapses: a newer alert replaces an older one the phone has not yet
        // shown, and a badge update must never take an undelivered alert's place.
        ...(collapse ? { "apns-collapse-id": "waiting" } : {}),
      },
      { aps },
    );
  }

  return {
    startActivity(startToken, channelId, content, timestamp) {
      return send(
        "start",
        config.pushBase,
        "POST",
        `/3/device/${startToken}`,
        {
          "apns-push-type": "liveactivity",
          "apns-topic": `${bundle}.push-type.liveactivity`,
          "apns-priority": "10",
        },
        {
          aps: {
            timestamp,
            event: "start",
            "content-state": contentState(content),
            "attributes-type": "WaitingAttributes",
            attributes: {},
            alert: ACTIVITY_ALERT,
            "input-push-channel": channelId,
          },
        },
      );
    },
    updateChannel: (channelId, content, timestamp) =>
      channelPush("channel_update", channelId, "update", content, timestamp),
    endChannel: (channelId, content, timestamp) =>
      channelPush("channel_end", channelId, "end", content, timestamp),
    alert: (deviceToken, badge) => devicePush("alert", deviceToken, "10", { alert: DEVICE_ALERT, badge }, true),
    badge: (deviceToken, badge) => devicePush("badge", deviceToken, "5", { badge }, false),
    createChannel() {
      return send(
        "channel_create",
        config.manageBase,
        "POST",
        `/1/apps/${bundle}/channels`,
        {},
        { "message-storage-policy": 1, "push-type": "LiveActivity" },
      );
    },
    deleteChannel(channelId) {
      return send(
        "channel_delete",
        config.manageBase,
        "DELETE",
        `/1/apps/${bundle}/channels`,
        { "apns-channel-id": channelId },
        undefined,
      );
    },
    close() {
      for (const { session } of sessions.values()) session.close();
      sessions.clear();
    },
  };
}

function errorCode(error: unknown): string {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" && /^[A-Z0-9_]{1,64}$/.test(code) ? code : "error";
}

export function pushFailure(reason: string): PushResult {
  return { ok: false, status: 0, reason, channelId: null, deadToken: false };
}

function reasonOf(body: string): string | null {
  try {
    const reason = (JSON.parse(body) as { reason?: unknown } | null)?.reason;
    return typeof reason === "string" && REASON.test(reason) ? reason : null;
  } catch {
    return null;
  }
}

function isExpiredToken(received: Exchange): boolean {
  return "status" in received && received.status === 403 && reasonOf(received.body) === "ExpiredProviderToken";
}

function toResult(received: Exchange): PushResult {
  if ("failure" in received) return pushFailure(received.failure);
  const reason = reasonOf(received.body);
  const header = received.headers["apns-channel-id"];
  return {
    ok: received.status >= 200 && received.status < 300,
    status: received.status,
    reason,
    channelId: typeof header === "string" && CHANNEL_ID.test(header) ? header : null,
    deadToken: received.status === 410 || (received.status === 400 && reason === "BadDeviceToken"),
  };
}
