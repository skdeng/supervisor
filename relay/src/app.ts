import type { IncomingMessage, ServerResponse } from "node:http";
import {
  bearerToken,
  enrollmentTokenHash,
  readSignedHeaders,
  readTime,
  safeEqual,
  signedMessage,
  verifySignature,
  withinClockAllowance,
  type Role,
} from "./auth.js";
import { pushFailure, type Apns, type PushResult } from "./apns.js";
import { declaredLength, discardBody, fail, noContent, ok, readBody, send, type Reply } from "./http.js";
import {
  deliveryOf,
  isCommand,
  nextTimestamp,
  planCommand,
  presenceStep,
  tickAction,
  type Plan,
  type Step,
} from "./island.js";
import type { Logger } from "./log.js";
import { newPairing, type Pairing, type Store } from "./store.js";
import {
  ID,
  ID_PATTERN,
  SHA256_HEX,
  UUID,
  UUID_PATTERN,
  decodeBase64,
  isCount,
  isRevision,
  parseJsonObject,
  pushToken,
  type Decoded,
} from "./validate.js";

export const MAX_PENDING_PAIRINGS = 4;
export const MAX_QUEUED_DECISIONS = 50;
export const DECISIONS_PER_READ = 20;
export const PENDING_LIFETIME_MS = 15 * 60 * 1000;
/** `macSeenAt` and `phoneSeenAt` are each rewritten at most this often. */
export const SEEN_WRITE_INTERVAL_MS = 30 * 1000;
/** An offer may not claim to expire further out than this. */
export const MAX_OFFER_LIFETIME_SECONDS = 15 * 60;
/** How often the island route applies its state again to what a racing write left behind. */
const ISLAND_WRITE_ATTEMPTS = 3;

export const LIMITS = {
  smallBody: 16 * 1024,
  snapshotBody: 1024 * 1024,
  snapshotFrame: 716_800,
  decisionFrame: 8_192,
  hello: 2_048,
  welcome: 256,
} as const;

const MIN_SECRET_LENGTH = 16;

export interface AppDeps {
  store: Store;
  apns: Apns;
  /** Milliseconds since 1970. */
  clock: () => number;
  log: Logger;
  adminToken: string;
  tickToken: string;
}

interface OpenContext {
  raw: Buffer;
  now: number;
}

interface PairingContext {
  pairing: Pairing;
  /** The decision id of a decision route, lowercase. */
  param: string;
  raw: Buffer;
  now: number;
}

interface OpenRoute {
  method: string;
  path: string;
  caller: "none" | "admin" | "tick";
  limit: number;
  handle(context: OpenContext): Promise<Reply>;
}

interface PairingRoute {
  method: string;
  pattern: RegExp;
  caller: "mac" | "phone" | "either" | "enrollment";
  limit: number;
  /** A phone is refused with `not_confirmed`, and the Mac with `conflict`, until the pairing is active. */
  gate?: "phone-active" | "mac-active";
  /** False for a route that deletes the pairing, where recording the Mac's last request would be a write to nothing. */
  recordsMac?: false;
  handle(context: PairingContext): Promise<Reply>;
}

const pairingPath = (suffix: string): RegExp =>
  new RegExp(`^/v1/pairings/(${ID_PATTERN})${suffix}$`);

function decodeKey(value: unknown): Buffer | null {
  const decoded = decodeBase64(value, 32, 32);
  return decoded.ok ? decoded.bytes : null;
}

/** The decoded bytes, or the reply that refuses them: 413 for a size breach, 400 otherwise. */
function frame(decoded: Decoded): Buffer | Reply {
  if (decoded.ok) return decoded.bytes;
  return fail(decoded.reason === "too_large" ? "too_large" : "bad_request");
}

const isReply = (value: Buffer | Reply): value is Reply => !Buffer.isBuffer(value);

/** A push token as lowercase hex, null when absent, undefined when present and malformed. */
function optionalToken(value: unknown): string | null | undefined {
  return value === undefined || value === null ? null : pushToken(value);
}

export function createApp(deps: AppDeps): (req: IncomingMessage, res: ServerResponse) => Promise<void> {
  const { store, apns, clock, log, adminToken, tickToken } = deps;
  if (adminToken.length < MIN_SECRET_LENGTH || tickToken.length < MIN_SECRET_LENGTH) {
    throw new Error(`ADMIN_TOKEN and TICK_TOKEN must be at least ${MIN_SECRET_LENGTH} characters`);
  }

  // Pushes

  async function channelFor(pairing: Pairing): Promise<string | null> {
    if (pairing.channelId !== null) return pairing.channelId;
    const created = await apns.createChannel();
    if (!created.ok || created.channelId === null) return null;
    const winner = await store.setChannel(pairing.id, created.channelId);
    // Two starts at once can each create a channel, and a pairing can be deleted between the
    // two calls. In both cases the channel just made has no owner and is released.
    if (winner !== created.channelId) await apns.deleteChannel(created.channelId);
    if (winner === null) return null;
    pairing.channelId = winner;
    return winner;
  }

  async function forgetToken(pairing: Pairing, which: "startToken" | "deviceToken"): Promise<void> {
    await store.clearToken(pairing.id, which);
    pairing[which] = null;
    log("token_cleared", { token: which });
  }

  async function runStep(pairing: Pairing, step: Step): Promise<PushResult> {
    switch (step.kind) {
      case "startActivity": {
        const channelId = await channelFor(pairing);
        if (channelId === null) return pushFailure("no_channel");
        const result = await apns.startActivity(step.token, channelId, step.content, step.timestamp);
        if (result.deadToken) await forgetToken(pairing, "startToken");
        return result;
      }
      case "channelUpdate":
        return pairing.channelId === null
          ? pushFailure("no_channel")
          : apns.updateChannel(pairing.channelId, step.content, step.timestamp);
      case "channelEnd":
        return pairing.channelId === null
          ? pushFailure("no_channel")
          : apns.endChannel(pairing.channelId, step.content, step.timestamp);
      case "alert":
      case "badge": {
        const result =
          step.kind === "alert"
            ? await apns.alert(step.token, step.badge)
            : await apns.badge(step.token, step.badge);
        if (result.deadToken) await forgetToken(pairing, "deviceToken");
        return result;
      }
    }
  }

  async function removePairing(pairing: Pairing): Promise<void> {
    if (pairing.channelId !== null) {
      const released = await apns.deleteChannel(pairing.channelId);
      // A channel that could not be released is not worth keeping the pairing for: deleting
      // is how a device is cut off.
      if (!released.ok) log("channel_release_failed", { status: released.status });
    }
    await store.deletePairing(pairing.id);
  }

  /**
   * Stores the state a command leaves behind. The write is conditional on the activity the
   * command was planned against; when a tick retired it first, the command's state is applied
   * to what the tick left.
   */
  async function commitIsland(pairing: Pairing, plan: Plan): Promise<void> {
    let base = pairing.island;
    for (let attempt = 0; attempt < ISLAND_WRITE_ATTEMPTS; attempt += 1) {
      const guard = { live: base.live, startedAt: base.startedAt };
      if (await store.setIsland(pairing.id, guard, plan.apply(base))) return;
      const fresh = await store.getPairing(pairing.id);
      if (fresh === null) return;
      base = fresh.island;
    }
    log("island_write_conflict");
  }

  async function noteMac(pairing: Pairing, now: number): Promise<void> {
    if (pairing.macSeenAt !== null && now - pairing.macSeenAt < SEEN_WRITE_INTERVAL_MS) return;
    try {
      await store.setSeen(pairing.id, "mac", now);
    } catch (error) {
      log("presence_failed", { error: errorName(error) });
    }
  }

  // Authentication

  /**
   * Proves a request came from one of the pairing's devices. The time is judged first and
   * from the header alone, so a device whose clock is wrong is told so whether or not its
   * pairing exists; every other failure is the same `null`.
   */
  async function authenticateSigned(
    req: IncomingMessage,
    raw: Buffer,
    id: string,
    roles: readonly Role[],
    now: number,
  ): Promise<{ pairing: Pairing; role: Role } | "clock_skew" | null> {
    const time = readTime(req.headers);
    if (time === null) return null;
    if (!withinClockAllowance(time, now)) return "clock_skew";
    const headers = readSignedHeaders(req.headers);
    if (headers === null || !roles.includes(headers.role)) return null;
    const pairing = await store.getPairing(id);
    if (pairing === null) return null;
    const key = headers.role === "mac" ? pairing.macSigning : pairing.phoneSigning;
    if (key === null) return null;
    const message = signedMessage(req.method ?? "", req.url ?? "", raw, headers);
    if (message === null || !verifySignature(key, message, headers.signature)) return null;
    // Recorded only for a request whose signature held, so a stranger cannot spend a
    // device's nonces or fill the table.
    if (!(await store.recordNonce(id, headers.role, headers.nonce, now))) return null;
    return { pairing, role: headers.role };
  }

  async function authenticateEnrollment(req: IncomingMessage, id: string): Promise<Pairing | null> {
    const token = bearerToken(req.headers.authorization);
    const presented = token === null ? null : enrollmentTokenHash(token);
    // A token that cannot be any pairing's is refused without reading one.
    if (presented === null) return null;
    const pairing = await store.getPairing(id);
    // A missing pairing is compared against a fixed string so both outcomes do the same work.
    const matches = safeEqual(presented, pairing?.enrollmentHash ?? "0".repeat(64));
    return pairing !== null && matches ? pairing : null;
  }

  // Routes that need no pairing

  const openRoutes: OpenRoute[] = [
    {
      method: "GET",
      path: "/health",
      caller: "none",
      limit: LIMITS.smallBody,
      handle: async () => ok({ status: "ok" }),
    },
    {
      method: "POST",
      path: "/v1/pairings",
      caller: "admin",
      limit: LIMITS.smallBody,
      async handle({ raw, now }) {
        const body = parseJsonObject(raw);
        if (body === null) return fail("bad_request");
        const { pairing, macSigning, enrollmentHash, expires } = body;
        const macKey = decodeKey(macSigning);
        if (
          typeof pairing !== "string" ||
          !ID.test(pairing) ||
          macKey === null ||
          typeof enrollmentHash !== "string" ||
          !SHA256_HEX.test(enrollmentHash) ||
          typeof expires !== "number" ||
          !Number.isSafeInteger(expires) ||
          expires < 1 ||
          expires > Math.floor(now / 1000) + MAX_OFFER_LIFETIME_SECONDS
        ) {
          return fail("bad_request");
        }
        const created = await store.createPairing(
          newPairing({ id: pairing, macSigning: macKey, enrollmentHash, expires, now }),
          MAX_PENDING_PAIRINGS,
        );
        if (created === "exists") return fail("conflict");
        if (created === "full") return fail("rate_limited");
        return { status: 201, body: {} };
      },
    },
    {
      method: "POST",
      path: "/v1/tick",
      caller: "tick",
      limit: LIMITS.smallBody,
      async handle({ now }) {
        await tick(now);
        return noContent;
      },
    },
  ];

  // Routes that belong to a pairing

  const pairingRoutes: PairingRoute[] = [
    {
      method: "POST",
      pattern: pairingPath("/enroll"),
      caller: "enrollment",
      limit: LIMITS.smallBody,
      async handle({ pairing, raw, now }) {
        const body = parseJsonObject(raw);
        if (body === null) return fail("bad_request");
        const phoneKey = decodeKey(body["phoneSigning"]);
        if (phoneKey === null) return fail("bad_request");
        const hello = frame(decodeBase64(body["hello"], 1, LIMITS.hello));
        if (isReply(hello)) return hello;
        const result = await store.enroll(pairing.id, phoneKey, hello, now);
        if (result === "conflict") return fail("conflict");
        if (result === "expired") return fail("expired");
        if (result === "missing") return fail("not_found");
        return noContent;
      },
    },
    {
      method: "GET",
      pattern: pairingPath("/hello"),
      caller: "mac",
      limit: LIMITS.smallBody,
      async handle({ pairing }) {
        return pairing.hello === null ? fail("not_found") : ok({ hello: pairing.hello.toString("base64") });
      },
    },
    {
      method: "PUT",
      pattern: pairingPath("/welcome"),
      caller: "mac",
      limit: LIMITS.smallBody,
      async handle({ pairing, raw }) {
        const body = parseJsonObject(raw);
        if (body === null) return fail("bad_request");
        const welcome = frame(decodeBase64(body["welcome"], 1, LIMITS.welcome));
        if (isReply(welcome)) return welcome;
        const result = await store.putWelcome(pairing.id, welcome);
        if (result === "conflict") return fail("conflict");
        if (result === "missing") return fail("not_found");
        return noContent;
      },
    },
    {
      method: "GET",
      pattern: pairingPath("/welcome"),
      caller: "phone",
      limit: LIMITS.smallBody,
      async handle({ pairing }) {
        return pairing.welcome === null ? fail("not_found") : ok({ welcome: pairing.welcome.toString("base64") });
      },
    },
    {
      method: "POST",
      pattern: pairingPath("/confirm"),
      caller: "mac",
      limit: LIMITS.smallBody,
      async handle({ pairing }) {
        const result = await store.confirm(pairing.id);
        if (result === "conflict") return fail("conflict");
        if (result === "missing") return fail("not_found");
        return noContent;
      },
    },
    {
      method: "DELETE",
      pattern: pairingPath(""),
      caller: "either",
      limit: LIMITS.smallBody,
      recordsMac: false,
      async handle({ pairing }) {
        await removePairing(pairing);
        return noContent;
      },
    },
    {
      method: "PUT",
      pattern: pairingPath("/snapshot"),
      caller: "mac",
      limit: LIMITS.snapshotBody,
      gate: "mac-active",
      async handle({ pairing, raw }) {
        const body = parseJsonObject(raw);
        if (body === null || !isRevision(body["revision"])) return fail("bad_request");
        const snapshot = frame(decodeBase64(body["frame"], 1, LIMITS.snapshotFrame));
        if (isReply(snapshot)) return snapshot;
        const written = await store.putSnapshot(pairing.id, body["revision"], snapshot);
        if (written === null) return fail("not_found");
        return ok({ stored: written.stored, revision: written.revision, phoneSeenAt: pairing.phoneSeenAt });
      },
    },
    {
      method: "GET",
      pattern: pairingPath("/snapshot"),
      caller: "phone",
      limit: LIMITS.smallBody,
      gate: "phone-active",
      async handle({ pairing, now }) {
        if (pairing.phoneSeenAt === null || now - pairing.phoneSeenAt >= SEEN_WRITE_INTERVAL_MS) {
          await store.setSeen(pairing.id, "phone", now);
        }
        const snapshot = await store.getSnapshot(pairing.id);
        if (snapshot === null) return fail("not_found");
        return ok({
          revision: snapshot.revision,
          frame: snapshot.frame.toString("base64"),
          macSeenAt: pairing.macSeenAt,
        });
      },
    },
    {
      method: "POST",
      pattern: pairingPath("/decisions"),
      caller: "phone",
      limit: LIMITS.smallBody,
      gate: "phone-active",
      async handle({ pairing, raw, now }) {
        const body = parseJsonObject(raw);
        const id = body?.["id"];
        if (body === null || typeof id !== "string" || !UUID.test(id)) {
          return fail("bad_request");
        }
        const decision = frame(decodeBase64(body["frame"], 1, LIMITS.decisionFrame));
        if (isReply(decision)) return decision;
        const queued = await store.addDecision(
          pairing.id,
          id.toLowerCase(),
          decision,
          now,
          MAX_QUEUED_DECISIONS,
        );
        return queued === "full" ? fail("rate_limited") : noContent;
      },
    },
    {
      method: "GET",
      pattern: pairingPath("/decisions"),
      caller: "mac",
      limit: LIMITS.smallBody,
      async handle({ pairing, now }) {
        const decisions = await store.listDecisions(pairing.id, now, DECISIONS_PER_READ);
        return ok({
          decisions: decisions.map((entry) => ({ id: entry.id, frame: entry.frame.toString("base64") })),
          phoneSeenAt: pairing.phoneSeenAt,
        });
      },
    },
    {
      method: "DELETE",
      pattern: pairingPath(`/decisions/(${UUID_PATTERN})`),
      caller: "mac",
      limit: LIMITS.smallBody,
      async handle({ pairing, param }) {
        await store.deleteDecision(pairing.id, param);
        return noContent;
      },
    },
    {
      method: "PUT",
      pattern: pairingPath("/push"),
      caller: "phone",
      limit: LIMITS.smallBody,
      gate: "phone-active",
      async handle({ pairing, raw }) {
        const body = parseJsonObject(raw);
        if (body === null || typeof body["activitiesEnabled"] !== "boolean") return fail("bad_request");
        // A token that is null or left out leaves the stored one as it is: the phone has no
        // way to know a token is dead, and Apple's answer to a push is what clears one.
        const startToken = optionalToken(body["startToken"]);
        const deviceToken = optionalToken(body["deviceToken"]);
        if (startToken === undefined || deviceToken === undefined) return fail("bad_request");
        await store.setPush(pairing.id, {
          ...(startToken === null ? {} : { startToken }),
          ...(deviceToken === null ? {} : { deviceToken }),
          activitiesEnabled: body["activitiesEnabled"],
        });
        return noContent;
      },
    },
    {
      method: "POST",
      pattern: pairingPath("/island"),
      caller: "mac",
      limit: LIMITS.smallBody,
      gate: "mac-active",
      async handle({ pairing, raw, now }) {
        const body = parseJsonObject(raw);
        if (
          body === null ||
          !isCommand(body["command"]) ||
          !isCount(body["ideas"]) ||
          !isCount(body["signIns"])
        ) {
          return fail("bad_request");
        }
        const command = body["command"];
        const plan = planCommand(
          pairing,
          pairing.island,
          command,
          { ideas: body["ideas"], signIns: body["signIns"] },
          now,
        );
        let delivered: "activity" | "alert" | "none" = "none";
        let accepted = true;
        if (plan.primary !== null) {
          const result = await runStep(pairing, plan.primary);
          accepted = result.ok;
          if (accepted) delivered = deliveryOf(plan.primary);
          else log("island_push_failed", { command, step: plan.primary.kind, status: result.status, reason: result.reason });
        }
        // The stored state follows what Apple accepted, so a refused push is not remembered as sent.
        if (accepted) {
          if (plan.after !== null) await runStep(pairing, plan.after);
          await commitIsland(pairing, plan);
        }
        return ok({ delivered });
      },
    },
  ];

  // Tick

  async function tick(now: number): Promise<void> {
    for (const pairing of await store.listPending()) {
      if (now - pairing.createdAt < PENDING_LIFETIME_MS) continue;
      try {
        await removePairing(pairing);
        log("pairing_expired", { state: pairing.state });
      } catch (error) {
        log("tick_failed", { step: "expire_pairing", error: errorName(error) });
      }
    }
    for (const pairing of await store.listLive()) {
      try {
        await tickLive(pairing, now);
      } catch (error) {
        log("tick_failed", { step: "island", error: errorName(error) });
      }
    }
  }

  /**
   * The tick is the only sender of presence pushes. A push that fails changes nothing, so the
   * next tick finds the same difference and tries again; a write that finds the activity
   * changed since the read is dropped, since what replaced it is newer.
   */
  async function tickLive(pairing: Pairing, now: number): Promise<void> {
    const { island } = pairing;
    const guard = { live: island.live, startedAt: island.startedAt };
    const action = tickAction(island, pairing.macSeenAt, now);
    if (action === "none") return;
    if (action === "expire") {
      const written = await store.patchIsland(pairing.id, guard, { live: false, asleep: false });
      log(written ? "island_expired" : "island_changed", { step: "expire" });
      return;
    }
    const asleep = action === "sleep";
    const timestamp = nextTimestamp(island.lastTimestamp, now);
    const result = await runStep(pairing, presenceStep(island, asleep, timestamp));
    if (!result.ok) {
      log("presence_push_failed", { asleep, status: result.status, reason: result.reason });
      return;
    }
    const written = await store.patchIsland(pairing.id, guard, { asleep, lastTimestamp: timestamp });
    log(written ? (asleep ? "mac_asleep" : "mac_awake") : "island_changed", { step: "presence" });
  }

  // Dispatch

  async function respond(req: IncomingMessage): Promise<Reply> {
    const method = req.method ?? "";
    const target = req.url ?? "";
    const query = target.indexOf("?");
    const pathname = query === -1 ? target : target.slice(0, query);
    const now = clock();

    /** The reply to a body over a route's limit, given before any of it is read when its length was declared. */
    const refuseLarge = (limit: number): Reply | null => {
      const declared = declaredLength(req);
      if (declared === null || declared <= limit) return null;
      discardBody(req, limit);
      return fail("too_large");
    };

    const open = openRoutes.find((route) => route.method === method && route.path === pathname);
    if (open !== undefined) {
      const refused = refuseLarge(open.limit);
      if (refused !== null) return refused;
      const raw = await readBody(req, open.limit);
      if (raw === null) return fail("too_large");
      const token = bearerToken(req.headers.authorization);
      if (open.caller === "admin" && !(token !== null && safeEqual(token, adminToken))) return fail("unauthorized");
      if (open.caller === "tick" && !(token !== null && safeEqual(token, tickToken))) return fail("unauthorized");
      return open.handle({ raw, now });
    }

    for (const route of pairingRoutes) {
      if (route.method !== method) continue;
      const match = route.pattern.exec(pathname);
      const id = match?.[1];
      if (id === undefined) continue;

      const refused = refuseLarge(route.limit);
      if (refused !== null) return refused;
      const raw = await readBody(req, route.limit);
      if (raw === null) return fail("too_large");

      let pairing: Pairing;
      if (route.caller === "enrollment") {
        const enrolling = await authenticateEnrollment(req, id);
        if (enrolling === null) return fail("unauthorized");
        pairing = enrolling;
      } else {
        const roles: readonly Role[] = route.caller === "either" ? ["mac", "phone"] : [route.caller];
        const signed = await authenticateSigned(req, raw, id, roles, now);
        if (signed === "clock_skew") return fail("clock_skew");
        if (signed === null) return fail("unauthorized");
        pairing = signed.pairing;
        if (signed.role === "mac" && route.recordsMac !== false) await noteMac(pairing, now);
      }

      if (route.gate === "phone-active" && pairing.state !== "active") return fail("not_confirmed");
      if (route.gate === "mac-active" && pairing.state !== "active") return fail("conflict");
      return route.handle({ pairing, param: (match?.[2] ?? "").toLowerCase(), raw, now });
    }
    return fail("not_found");
  }

  return async (req, res) => {
    let reply: Reply;
    try {
      reply = await respond(req);
    } catch (error) {
      log("request_failed", { error: errorName(error), code: errorCodeOf(error) });
      reply = fail("unavailable");
    }
    // A connection the server has already cut, a stalled upload for one, has nothing to send to.
    if (!res.headersSent && !res.destroyed) send(res, reply);
  };
}

function errorName(error: unknown): string {
  return error instanceof Error ? error.name : "unknown";
}

function errorCodeOf(error: unknown): string | number | null {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" || typeof code === "number" ? code : null;
}
