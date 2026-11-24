import type { Role } from "./auth.js";
import { IDLE_ISLAND, type IslandState } from "./island.js";

export type PairingState = "offered" | "enrolled" | "active";

export interface Pairing {
  id: string;
  macSigning: Buffer;
  phoneSigning: Buffer | null;
  /** Hex SHA-256 of the enrollment token's bytes. */
  enrollmentHash: string;
  /** Seconds since 1970, by the Mac's clock when it made the offer. */
  expires: number;
  state: PairingState;
  hello: Buffer | null;
  /** The sealed value the Mac leaves for the phone between enrolling and confirmation. */
  welcome: Buffer | null;
  /** Milliseconds since 1970 by the relay's clock. */
  createdAt: number;
  macSeenAt: number | null;
  phoneSeenAt: number | null;
  startToken: string | null;
  deviceToken: string | null;
  activitiesEnabled: boolean;
  channelId: string | null;
  island: IslandState;
}

/** What the phone reports. A token that is absent leaves the stored one as it is. */
export interface PushRegistration {
  startToken?: string;
  deviceToken?: string;
  activitiesEnabled: boolean;
}

export interface QueuedDecision {
  id: string;
  frame: Buffer;
}

export type CreateResult = "created" | "exists" | "full";
export type EnrollResult = "enrolled" | "missing" | "conflict" | "expired";
export type WelcomeResult = "stored" | "missing" | "conflict";
export type ConfirmResult = "confirmed" | "missing" | "conflict";
export type QueueResult = "queued" | "exists" | "full";

export interface SnapshotWrite {
  stored: boolean;
  /** The revision the relay holds once the write is done. */
  revision: number;
}

/**
 * The part of the island state a write is conditional on. An activity is identified by when it
 * started and whether it is live; a write made from a read taken before another one landed is
 * refused instead of overwriting it.
 */
export interface IslandGuard {
  live: boolean;
  startedAt: number;
}

/** The island fields a tick may change. `lastTimestamp` only ever moves up. */
export interface IslandPatch {
  live?: boolean;
  asleep?: boolean;
  lastTimestamp?: number;
}

export interface ProviderToken {
  token: string;
  /** Milliseconds since 1970 at which the token was issued. */
  issuedAt: number;
}

export interface ProviderTokenRequest {
  now: number;
  /** A stored token younger than this is returned as it is. */
  maxAgeMs: number;
  /** A token Apple refused. A stored token that differs from it was issued since and is returned. */
  replacing?: string;
  /** Signs a new provider token. */
  issue: () => string;
}

/** How long a queued decision waits for the Mac. */
export const DECISION_RETENTION_MS = 14 * 24 * 60 * 60 * 1000;

/**
 * How long a nonce is remembered: longer than the 10 minutes a signed request can stay inside
 * the time window (300 seconds either side of the relay's clock), so no request is accepted
 * twice.
 */
export const NONCE_RETENTION_MS = 11 * 60 * 1000;

export interface Store {
  /** Creates the pairing unless its id exists or `maxPending` pairings are not yet active. */
  createPairing(pairing: Pairing, maxPending: number): Promise<CreateResult>;
  getPairing(id: string): Promise<Pairing | null>;
  /** Records the phone's keys and hello if the pairing is offered and unexpired. */
  enroll(id: string, phoneSigning: Buffer, hello: Buffer, now: number): Promise<EnrollResult>;
  /** Stores the welcome, replacing an earlier one, while the pairing is enrolled. */
  putWelcome(id: string, welcome: Buffer): Promise<WelcomeResult>;
  /** Makes an enrolled pairing that holds a welcome active. */
  confirm(id: string): Promise<ConfirmResult>;
  /** Deletes the pairing and everything stored under it. */
  deletePairing(id: string): Promise<void>;
  /** Pairings that are not yet active. */
  listPending(): Promise<Pairing[]>;
  /** Pairings whose island is marked live. */
  listLive(): Promise<Pairing[]>;

  /**
   * Stores the snapshot when `revision` is above the stored one. Answers whether it did and the
   * revision held afterwards, or null when the pairing does not exist.
   */
  putSnapshot(id: string, revision: number, frame: Buffer): Promise<SnapshotWrite | null>;
  getSnapshot(id: string): Promise<{ revision: number; frame: Buffer } | null>;

  /** Queues a decision unless its id is queued or `max` are waiting. */
  addDecision(id: string, decision: string, frame: Buffer, now: number, max: number): Promise<QueueResult>;
  /** The oldest decisions still waiting: by the millisecond each arrived, then by id. */
  listDecisions(id: string, now: number, limit: number): Promise<QueuedDecision[]>;
  deleteDecision(id: string, decision: string): Promise<void>;

  /**
   * Remembers a nonce. False when the pairing has seen it for that role within
   * `NONCE_RETENTION_MS`, and false when the pairing does not exist, so a request that outlived
   * its pairing leaves nothing behind.
   */
  recordNonce(id: string, role: Role, nonce: string, now: number): Promise<boolean>;

  setSeen(id: string, role: Role, now: number): Promise<void>;
  setPush(id: string, push: PushRegistration): Promise<void>;
  clearToken(id: string, which: "startToken" | "deviceToken"): Promise<void>;
  /** Replaces the island state if its guard still holds; false when it does not. */
  setIsland(id: string, guard: IslandGuard, next: IslandState): Promise<boolean>;
  /** Changes only the named island fields if the guard still holds; false when it does not. */
  patchIsland(id: string, guard: IslandGuard, patch: IslandPatch): Promise<boolean>;
  /** Stores the channel id unless one is stored; returns the one now stored, or null when the pairing does not exist. */
  setChannel(id: string, channelId: string): Promise<string | null>;

  providerToken(request: ProviderTokenRequest): Promise<ProviderToken>;
}

interface MemoryRecord {
  pairing: Pairing;
  snapshot: { revision: number; frame: Buffer } | null;
  decisions: Map<string, { frame: Buffer; createdAt: number }>;
  nonces: Map<string, number>;
}

function copyPairing(pairing: Pairing): Pairing {
  return {
    ...pairing,
    macSigning: Buffer.from(pairing.macSigning),
    phoneSigning: pairing.phoneSigning && Buffer.from(pairing.phoneSigning),
    hello: pairing.hello && Buffer.from(pairing.hello),
    welcome: pairing.welcome && Buffer.from(pairing.welcome),
    island: { ...pairing.island },
  };
}

function guarded(island: IslandState, guard: IslandGuard): boolean {
  return island.live === guard.live && island.startedAt === guard.startedAt;
}

/** A store in process memory, with the semantics the Firestore store provides. */
export class MemoryStore implements Store {
  private records = new Map<string, MemoryRecord>();
  private provider: ProviderToken | null = null;

  async createPairing(pairing: Pairing, maxPending: number): Promise<CreateResult> {
    if (this.records.has(pairing.id)) return "exists";
    if ((await this.listPending()).length >= maxPending) return "full";
    this.records.set(pairing.id, {
      pairing: copyPairing(pairing),
      snapshot: null,
      decisions: new Map(),
      nonces: new Map(),
    });
    return "created";
  }

  async getPairing(id: string): Promise<Pairing | null> {
    const record = this.records.get(id);
    return record ? copyPairing(record.pairing) : null;
  }

  async enroll(id: string, phoneSigning: Buffer, hello: Buffer, now: number): Promise<EnrollResult> {
    const record = this.records.get(id);
    if (!record) return "missing";
    const { pairing } = record;
    if (pairing.state !== "offered") return "conflict";
    if (now >= pairing.expires * 1000) return "expired";
    pairing.phoneSigning = Buffer.from(phoneSigning);
    pairing.hello = Buffer.from(hello);
    pairing.state = "enrolled";
    return "enrolled";
  }

  async putWelcome(id: string, welcome: Buffer): Promise<WelcomeResult> {
    const record = this.records.get(id);
    if (!record) return "missing";
    if (record.pairing.state !== "enrolled") return "conflict";
    record.pairing.welcome = Buffer.from(welcome);
    return "stored";
  }

  async confirm(id: string): Promise<ConfirmResult> {
    const record = this.records.get(id);
    if (!record) return "missing";
    if (record.pairing.state !== "enrolled" || record.pairing.welcome === null) return "conflict";
    record.pairing.state = "active";
    return "confirmed";
  }

  async deletePairing(id: string): Promise<void> {
    this.records.delete(id);
  }

  async listPending(): Promise<Pairing[]> {
    return [...this.records.values()]
      .filter((record) => record.pairing.state !== "active")
      .map((record) => copyPairing(record.pairing));
  }

  async listLive(): Promise<Pairing[]> {
    return [...this.records.values()]
      .filter((record) => record.pairing.island.live)
      .map((record) => copyPairing(record.pairing));
  }

  async putSnapshot(id: string, revision: number, frame: Buffer): Promise<SnapshotWrite | null> {
    const record = this.records.get(id);
    if (!record) return null;
    if (record.snapshot && revision <= record.snapshot.revision) {
      return { stored: false, revision: record.snapshot.revision };
    }
    record.snapshot = { revision, frame: Buffer.from(frame) };
    return { stored: true, revision };
  }

  async getSnapshot(id: string): Promise<{ revision: number; frame: Buffer } | null> {
    const snapshot = this.records.get(id)?.snapshot;
    return snapshot ? { revision: snapshot.revision, frame: Buffer.from(snapshot.frame) } : null;
  }

  async addDecision(
    id: string,
    decision: string,
    frame: Buffer,
    now: number,
    max: number,
  ): Promise<QueueResult> {
    const record = this.records.get(id);
    if (!record) return "full";
    if (record.decisions.has(decision)) return "exists";
    const waiting = [...record.decisions.values()].filter((entry) => entry.createdAt > now - DECISION_RETENTION_MS);
    if (waiting.length >= max) return "full";
    record.decisions.set(decision, { frame: Buffer.from(frame), createdAt: now });
    return "queued";
  }

  async listDecisions(id: string, now: number, limit: number): Promise<QueuedDecision[]> {
    const record = this.records.get(id);
    if (!record) return [];
    return [...record.decisions.entries()]
      .filter(([, entry]) => entry.createdAt > now - DECISION_RETENTION_MS)
      .sort(([idA, a], [idB, b]) => a.createdAt - b.createdAt || (idA < idB ? -1 : idA > idB ? 1 : 0))
      .slice(0, limit)
      .map(([decision, entry]) => ({ id: decision, frame: Buffer.from(entry.frame) }));
  }

  async deleteDecision(id: string, decision: string): Promise<void> {
    this.records.get(id)?.decisions.delete(decision);
  }

  async recordNonce(id: string, role: Role, nonce: string, now: number): Promise<boolean> {
    const record = this.records.get(id);
    if (!record) return false;
    for (const [key, expireAt] of record.nonces) {
      if (expireAt <= now) record.nonces.delete(key);
    }
    const key = `${role}:${nonce}`;
    if (record.nonces.has(key)) return false;
    record.nonces.set(key, now + NONCE_RETENTION_MS);
    return true;
  }

  async setSeen(id: string, role: Role, now: number): Promise<void> {
    const pairing = this.records.get(id)?.pairing;
    if (!pairing) return;
    if (role === "mac") pairing.macSeenAt = now;
    else pairing.phoneSeenAt = now;
  }

  async setPush(id: string, push: PushRegistration): Promise<void> {
    const pairing = this.records.get(id)?.pairing;
    if (!pairing) return;
    if (push.startToken !== undefined) pairing.startToken = push.startToken;
    if (push.deviceToken !== undefined) pairing.deviceToken = push.deviceToken;
    pairing.activitiesEnabled = push.activitiesEnabled;
  }

  async clearToken(id: string, which: "startToken" | "deviceToken"): Promise<void> {
    const pairing = this.records.get(id)?.pairing;
    if (pairing) pairing[which] = null;
  }

  async setIsland(id: string, guard: IslandGuard, next: IslandState): Promise<boolean> {
    const pairing = this.records.get(id)?.pairing;
    if (!pairing || !guarded(pairing.island, guard)) return false;
    pairing.island = { ...next, lastTimestamp: Math.max(pairing.island.lastTimestamp, next.lastTimestamp) };
    return true;
  }

  async patchIsland(id: string, guard: IslandGuard, patch: IslandPatch): Promise<boolean> {
    const pairing = this.records.get(id)?.pairing;
    if (!pairing || !guarded(pairing.island, guard)) return false;
    const { island } = pairing;
    if (patch.live !== undefined) island.live = patch.live;
    if (patch.asleep !== undefined) island.asleep = patch.asleep;
    if (patch.lastTimestamp !== undefined) island.lastTimestamp = Math.max(island.lastTimestamp, patch.lastTimestamp);
    return true;
  }

  async setChannel(id: string, channelId: string): Promise<string | null> {
    const pairing = this.records.get(id)?.pairing;
    if (!pairing) return null;
    pairing.channelId ??= channelId;
    return pairing.channelId;
  }

  async providerToken(request: ProviderTokenRequest): Promise<ProviderToken> {
    const stored = this.provider;
    if (stored && request.now - stored.issuedAt < request.maxAgeMs && stored.token !== request.replacing) {
      return { ...stored };
    }
    this.provider = { token: request.issue(), issuedAt: request.now };
    return { ...this.provider };
  }

  /** Counts of what is stored under a pairing, for tests that check a delete removed it all. */
  footprint(id: string): { pairing: boolean; snapshot: boolean; decisions: number; nonces: number } {
    const record = this.records.get(id);
    return {
      pairing: record !== undefined,
      snapshot: record?.snapshot != null,
      decisions: record?.decisions.size ?? 0,
      nonces: record?.nonces.size ?? 0,
    };
  }
}

export function newPairing(fields: {
  id: string;
  macSigning: Buffer;
  enrollmentHash: string;
  expires: number;
  now: number;
}): Pairing {
  return {
    id: fields.id,
    macSigning: fields.macSigning,
    phoneSigning: null,
    enrollmentHash: fields.enrollmentHash,
    expires: fields.expires,
    state: "offered",
    hello: null,
    welcome: null,
    createdAt: fields.now,
    macSeenAt: null,
    phoneSeenAt: null,
    startToken: null,
    deviceToken: null,
    activitiesEnabled: false,
    channelId: null,
    island: { ...IDLE_ISLAND },
  };
}
