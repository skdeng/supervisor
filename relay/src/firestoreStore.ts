import {
  Timestamp,
  type CollectionReference,
  type DocumentData,
  type DocumentReference,
  type Firestore,
} from "@google-cloud/firestore";
import type { Role } from "./auth.js";
import { IDLE_ISLAND, type IslandState } from "./island.js";
import {
  DECISION_RETENTION_MS,
  NONCE_RETENTION_MS,
  type ConfirmResult,
  type CreateResult,
  type EnrollResult,
  type IslandGuard,
  type IslandPatch,
  type Pairing,
  type PairingState,
  type ProviderToken,
  type ProviderTokenRequest,
  type PushRegistration,
  type QueuedDecision,
  type QueueResult,
  type SnapshotWrite,
  type Store,
  type WelcomeResult,
} from "./store.js";

// gRPC status codes, which is how the client library reports these.
const NOT_FOUND = 5;

const PENDING_STATES: PairingState[] = ["offered", "enrolled"];

function codeOf(error: unknown): unknown {
  return (error as { code?: unknown } | null)?.code;
}

function bytes(value: unknown): Buffer | null {
  return value instanceof Uint8Array ? Buffer.from(value) : null;
}

function toIsland(value: unknown): IslandState {
  const island = (value ?? {}) as Partial<IslandState>;
  return {
    live: island.live ?? IDLE_ISLAND.live,
    startedAt: island.startedAt ?? IDLE_ISLAND.startedAt,
    ideas: island.ideas ?? IDLE_ISLAND.ideas,
    signIns: island.signIns ?? IDLE_ISLAND.signIns,
    asleep: island.asleep ?? IDLE_ISLAND.asleep,
    lastTimestamp: island.lastTimestamp ?? IDLE_ISLAND.lastTimestamp,
  };
}

function toPairing(id: string, data: DocumentData): Pairing {
  return {
    id,
    macSigning: bytes(data["macSigning"]) ?? Buffer.alloc(0),
    phoneSigning: bytes(data["phoneSigning"]),
    enrollmentHash: String(data["enrollmentHash"]),
    expires: Number(data["expires"]),
    state: data["state"] as PairingState,
    hello: bytes(data["hello"]),
    welcome: bytes(data["welcome"]),
    createdAt: Number(data["createdAt"]),
    macSeenAt: typeof data["macSeenAt"] === "number" ? data["macSeenAt"] : null,
    phoneSeenAt: typeof data["phoneSeenAt"] === "number" ? data["phoneSeenAt"] : null,
    startToken: typeof data["startToken"] === "string" ? data["startToken"] : null,
    deviceToken: typeof data["deviceToken"] === "string" ? data["deviceToken"] : null,
    activitiesEnabled: data["activitiesEnabled"] === true,
    channelId: typeof data["channelId"] === "string" ? data["channelId"] : null,
    island: toIsland(data["island"]),
  };
}

function toData(pairing: Pairing): DocumentData {
  return {
    macSigning: pairing.macSigning,
    phoneSigning: pairing.phoneSigning,
    enrollmentHash: pairing.enrollmentHash,
    expires: pairing.expires,
    state: pairing.state,
    hello: pairing.hello,
    welcome: pairing.welcome,
    createdAt: pairing.createdAt,
    macSeenAt: pairing.macSeenAt,
    phoneSeenAt: pairing.phoneSeenAt,
    startToken: pairing.startToken,
    deviceToken: pairing.deviceToken,
    activitiesEnabled: pairing.activitiesEnabled,
    channelId: pairing.channelId,
    island: { ...pairing.island },
  };
}

function guarded(island: IslandState, guard: IslandGuard): boolean {
  return island.live === guard.live && island.startedAt === guard.startedAt;
}

/**
 * The relay's storage in Firestore.
 *
 * Every read that decides a write runs in a transaction. Queries use one equality or one range
 * on a single field, so Firestore's automatic indexes serve them and no composite index is
 * needed. Documents under `decisions/` and `nonces/` carry an `expireAt` timestamp for a TTL
 * policy on those collection groups; the reads also filter on age, since TTL deletion lags.
 */
export class FirestoreStore implements Store {
  private readonly pairings: CollectionReference;

  constructor(private readonly db: Firestore) {
    this.pairings = db.collection("pairings");
  }

  private ref(id: string): DocumentReference {
    return this.pairings.doc(id);
  }

  private decisions(id: string): CollectionReference {
    return this.ref(id).collection("decisions");
  }

  private async updateIfPresent(ref: DocumentReference, data: DocumentData): Promise<void> {
    try {
      await ref.update(data);
    } catch (error) {
      // The pairing was deleted while the request ran; there is nothing left to update.
      if (codeOf(error) !== NOT_FOUND) throw error;
    }
  }

  createPairing(pairing: Pairing, maxPending: number): Promise<CreateResult> {
    return this.db.runTransaction<CreateResult>(async (tx) => {
      const ref = this.ref(pairing.id);
      if ((await tx.get(ref)).exists) return "exists";
      const pending = await tx.get(this.pairings.where("state", "in", PENDING_STATES).select());
      if (pending.size >= maxPending) return "full";
      tx.create(ref, toData(pairing));
      return "created";
    });
  }

  async getPairing(id: string): Promise<Pairing | null> {
    const snapshot = await this.ref(id).get();
    const data = snapshot.data();
    return data === undefined ? null : toPairing(id, data);
  }

  enroll(id: string, phoneSigning: Buffer, hello: Buffer, now: number): Promise<EnrollResult> {
    return this.db.runTransaction<EnrollResult>(async (tx) => {
      const ref = this.ref(id);
      const data = (await tx.get(ref)).data();
      if (data === undefined) return "missing";
      if (data["state"] !== "offered") return "conflict";
      if (now >= Number(data["expires"]) * 1000) return "expired";
      tx.update(ref, { phoneSigning, hello, state: "enrolled" satisfies PairingState });
      return "enrolled";
    });
  }

  putWelcome(id: string, welcome: Buffer): Promise<WelcomeResult> {
    return this.db.runTransaction<WelcomeResult>(async (tx) => {
      const ref = this.ref(id);
      const data = (await tx.get(ref)).data();
      if (data === undefined) return "missing";
      if (data["state"] !== "enrolled") return "conflict";
      tx.update(ref, { welcome });
      return "stored";
    });
  }

  confirm(id: string): Promise<ConfirmResult> {
    return this.db.runTransaction<ConfirmResult>(async (tx) => {
      const ref = this.ref(id);
      const data = (await tx.get(ref)).data();
      if (data === undefined) return "missing";
      if (data["state"] !== "enrolled" || !(data["welcome"] instanceof Uint8Array)) return "conflict";
      tx.update(ref, { state: "active" satisfies PairingState });
      return "confirmed";
    });
  }

  async deletePairing(id: string): Promise<void> {
    await this.db.recursiveDelete(this.ref(id));
  }

  async listPending(): Promise<Pairing[]> {
    const result = await this.pairings.where("state", "in", PENDING_STATES).get();
    return result.docs.map((doc) => toPairing(doc.id, doc.data()));
  }

  async listLive(): Promise<Pairing[]> {
    const result = await this.pairings.where("island.live", "==", true).get();
    return result.docs.map((doc) => toPairing(doc.id, doc.data()));
  }

  putSnapshot(id: string, revision: number, frame: Buffer): Promise<SnapshotWrite | null> {
    return this.db.runTransaction<SnapshotWrite | null>(async (tx) => {
      const snapshot = this.ref(id).collection("frames").doc("snapshot");
      // Reading the pairing keeps a write that races a delete from leaving a frame behind.
      const [pairing, stored] = await Promise.all([tx.get(this.ref(id)), tx.get(snapshot)]);
      if (!pairing.exists) return null;
      const current = stored.data()?.["revision"];
      if (typeof current === "number" && revision <= current) return { stored: false, revision: current };
      tx.set(snapshot, { revision, frame });
      return { stored: true, revision };
    });
  }

  async getSnapshot(id: string): Promise<{ revision: number; frame: Buffer } | null> {
    const data = (await this.ref(id).collection("frames").doc("snapshot").get()).data();
    const frame = bytes(data?.["frame"]);
    return data === undefined || frame === null ? null : { revision: Number(data["revision"]), frame };
  }

  addDecision(
    id: string,
    decision: string,
    frame: Buffer,
    now: number,
    max: number,
  ): Promise<QueueResult> {
    return this.db.runTransaction<QueueResult>(async (tx) => {
      const ref = this.decisions(id).doc(decision);
      const waiting = this.decisions(id)
        .where("createdAt", ">", now - DECISION_RETENTION_MS)
        .select()
        .limit(max);
      const [pairing, existing, queue] = await Promise.all([tx.get(this.ref(id)), tx.get(ref), tx.get(waiting)]);
      if (!pairing.exists) return "full";
      if (existing.exists) return "exists";
      if (queue.size >= max) return "full";
      tx.create(ref, {
        frame,
        createdAt: now,
        expireAt: Timestamp.fromMillis(now + DECISION_RETENTION_MS),
      });
      return "queued";
    });
  }

  async listDecisions(id: string, now: number, limit: number): Promise<QueuedDecision[]> {
    // Ordering by `createdAt` alone leaves equal milliseconds in document-id order, which is
    // how Firestore breaks every tie.
    const result = await this.decisions(id)
      .where("createdAt", ">", now - DECISION_RETENTION_MS)
      .orderBy("createdAt")
      .limit(limit)
      .get();
    return result.docs.flatMap((doc) => {
      const frame = bytes(doc.get("frame"));
      return frame === null ? [] : [{ id: doc.id, frame }];
    });
  }

  async deleteDecision(id: string, decision: string): Promise<void> {
    await this.decisions(id).doc(decision).delete();
  }

  recordNonce(id: string, role: Role, nonce: string, now: number): Promise<boolean> {
    const ref = this.ref(id).collection("nonces").doc(`${role}:${nonce}`);
    return this.db.runTransaction<boolean>(async (tx) => {
      // The pairing is read in the same transaction so that a request that outlived it leaves
      // no nonce behind.
      const [pairing, held] = await Promise.all([tx.get(this.ref(id)), tx.get(ref)]);
      if (!pairing.exists) return false;
      const expireAt = held.get("expireAt");
      // TTL deletion lags, so a document can outlive its retention; one that has is replaced.
      if (held.exists && expireAt instanceof Timestamp && expireAt.toMillis() > now) return false;
      tx.set(ref, { expireAt: Timestamp.fromMillis(now + NONCE_RETENTION_MS) });
      return true;
    });
  }

  async setSeen(id: string, role: Role, now: number): Promise<void> {
    await this.updateIfPresent(this.ref(id), { [role === "mac" ? "macSeenAt" : "phoneSeenAt"]: now });
  }

  async setPush(id: string, push: PushRegistration): Promise<void> {
    await this.updateIfPresent(this.ref(id), {
      ...(push.startToken === undefined ? {} : { startToken: push.startToken }),
      ...(push.deviceToken === undefined ? {} : { deviceToken: push.deviceToken }),
      activitiesEnabled: push.activitiesEnabled,
    });
  }

  async clearToken(id: string, which: "startToken" | "deviceToken"): Promise<void> {
    await this.updateIfPresent(this.ref(id), { [which]: null });
  }

  setIsland(id: string, guard: IslandGuard, next: IslandState): Promise<boolean> {
    return this.db.runTransaction<boolean>(async (tx) => {
      const ref = this.ref(id);
      const data = (await tx.get(ref)).data();
      if (data === undefined) return false;
      const island = toIsland(data["island"]);
      if (!guarded(island, guard)) return false;
      tx.update(ref, {
        island: { ...next, lastTimestamp: Math.max(island.lastTimestamp, next.lastTimestamp) },
      });
      return true;
    });
  }

  patchIsland(id: string, guard: IslandGuard, patch: IslandPatch): Promise<boolean> {
    return this.db.runTransaction<boolean>(async (tx) => {
      const ref = this.ref(id);
      const data = (await tx.get(ref)).data();
      if (data === undefined) return false;
      const island = toIsland(data["island"]);
      if (!guarded(island, guard)) return false;
      // Dotted paths change only the named fields, leaving the counts an island command wrote.
      const fields: DocumentData = {};
      if (patch.live !== undefined) fields["island.live"] = patch.live;
      if (patch.asleep !== undefined) fields["island.asleep"] = patch.asleep;
      if (patch.lastTimestamp !== undefined) {
        fields["island.lastTimestamp"] = Math.max(island.lastTimestamp, patch.lastTimestamp);
      }
      tx.update(ref, fields);
      return true;
    });
  }

  setChannel(id: string, channelId: string): Promise<string | null> {
    return this.db.runTransaction<string | null>(async (tx) => {
      const ref = this.ref(id);
      const data = (await tx.get(ref)).data();
      if (data === undefined) return null;
      if (typeof data["channelId"] === "string") return data["channelId"];
      tx.update(ref, { channelId });
      return channelId;
    });
  }

  providerToken(request: ProviderTokenRequest): Promise<ProviderToken> {
    const ref = this.db.collection("config").doc("apns");
    return this.db.runTransaction<ProviderToken>(async (tx) => {
      const stored = (await tx.get(ref)).data();
      if (
        typeof stored?.["token"] === "string" &&
        typeof stored["issuedAt"] === "number" &&
        request.now - stored["issuedAt"] < request.maxAgeMs &&
        stored["token"] !== request.replacing
      ) {
        return { token: stored["token"], issuedAt: stored["issuedAt"] };
      }
      const token = request.issue();
      tx.set(ref, { token, issuedAt: request.now });
      return { token, issuedAt: request.now };
    });
  }
}
