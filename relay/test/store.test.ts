import assert from "node:assert/strict";
import test from "node:test";
import { IDLE_ISLAND, type IslandState } from "../src/island.js";
import { DECISION_RETENTION_MS, MemoryStore, NONCE_RETENTION_MS, newPairing } from "../src/store.js";

const NOW = 1_763_900_000_000;
const ID = "pairing-id-for-store-tests";

async function storeWithPairing(): Promise<MemoryStore> {
  const store = new MemoryStore();
  const created = await store.createPairing(
    newPairing({ id: ID, macSigning: Buffer.alloc(32, 1), enrollmentHash: "0".repeat(64), expires: NOW / 1000 + 300, now: NOW }),
    4,
  );
  assert.equal(created, "created");
  return store;
}

const island = (changes: Partial<IslandState> = {}): IslandState => ({ ...IDLE_ISLAND, ...changes });
const held = async (store: MemoryStore): Promise<IslandState> => (await store.getPairing(ID))?.island ?? island();

test("nonces are kept for 11 minutes", async () => {
  assert.equal(NONCE_RETENTION_MS, 11 * 60 * 1000);
  const store = await storeWithPairing();
  assert.equal(await store.recordNonce(ID, "mac", "nonce-one-0123456789", NOW), true);
  assert.equal(await store.recordNonce(ID, "mac", "nonce-one-0123456789", NOW + NONCE_RETENTION_MS - 1), false);
  assert.equal(await store.recordNonce(ID, "mac", "nonce-one-0123456789", NOW + NONCE_RETENTION_MS), true);
});

test("a nonce for a pairing that does not exist is refused and leaves nothing behind", async () => {
  const store = new MemoryStore();
  assert.equal(await store.recordNonce(ID, "mac", "nonce-one-0123456789", NOW), false);
  assert.deepEqual(store.footprint(ID), { pairing: false, snapshot: false, decisions: 0, nonces: 0 });
});

test("decisions are listed by creation millisecond and then by id", async () => {
  const store = await storeWithPairing();
  const frame = Buffer.from("d");
  for (const [id, at] of [
    ["cccccccc-0000-4000-8000-000000000000", NOW],
    ["aaaaaaaa-0000-4000-8000-000000000000", NOW],
    ["bbbbbbbb-0000-4000-8000-000000000000", NOW - 1],
    ["00000000-0000-4000-8000-000000000000", NOW + 1],
  ] as const) {
    assert.equal(await store.addDecision(ID, id, frame, at, 50), "queued");
  }
  const listed = await store.listDecisions(ID, NOW + 1, 20);
  assert.deepEqual(listed.map((entry) => entry.id), [
    "bbbbbbbb-0000-4000-8000-000000000000",
    "aaaaaaaa-0000-4000-8000-000000000000",
    "cccccccc-0000-4000-8000-000000000000",
    "00000000-0000-4000-8000-000000000000",
  ]);
  assert.equal((await store.listDecisions(ID, NOW + 1, 2)).length, 2);
});

test("a decision stops counting 14 days after it arrived", async () => {
  const store = await storeWithPairing();
  await store.addDecision(ID, "aaaaaaaa-0000-4000-8000-000000000000", Buffer.from("d"), NOW, 1);
  assert.equal((await store.listDecisions(ID, NOW + DECISION_RETENTION_MS - 1, 20)).length, 1);
  assert.equal((await store.listDecisions(ID, NOW + DECISION_RETENTION_MS, 20)).length, 0);
  assert.equal(await store.addDecision(ID, "bbbbbbbb-0000-4000-8000-000000000000", Buffer.from("d"), NOW + DECISION_RETENTION_MS, 1), "queued");
});

test("an island write is refused when the activity it was made against is not the one held", async () => {
  const store = await storeWithPairing();
  const started = island({ live: true, startedAt: NOW, ideas: 1 });
  assert.equal(await store.setIsland(ID, { live: false, startedAt: 0 }, started), true);

  assert.equal(await store.setIsland(ID, { live: false, startedAt: 0 }, island({ ideas: 9 })), false);
  assert.equal(await store.setIsland(ID, { live: true, startedAt: NOW - 1 }, island({ ideas: 9 })), false);
  assert.deepEqual(await held(store), started);
  assert.equal(await store.setIsland(ID, { live: true, startedAt: NOW }, island({ live: true, startedAt: NOW, ideas: 4 })), true);
  assert.equal((await held(store)).ideas, 4);
  assert.equal(await store.setIsland("missing-pairing-id-0000", { live: false, startedAt: 0 }, started), false);
});

test("an island patch changes only the fields it names, and only under its guard", async () => {
  const store = await storeWithPairing();
  const guard = { live: true, startedAt: NOW };
  await store.setIsland(ID, { live: false, startedAt: 0 }, island({ live: true, startedAt: NOW, ideas: 5, signIns: 2 }));

  assert.equal(await store.patchIsland(ID, guard, { asleep: true }), true);
  assert.deepEqual(await held(store), island({ live: true, startedAt: NOW, ideas: 5, signIns: 2, asleep: true }));
  assert.equal(await store.patchIsland(ID, { live: true, startedAt: NOW + 1 }, { asleep: false }), false);
  assert.equal(await store.patchIsland(ID, { live: false, startedAt: NOW }, { asleep: false }), false);
  assert.equal((await held(store)).asleep, true);

  assert.equal(await store.patchIsland(ID, guard, { live: false, asleep: false }), true);
  assert.deepEqual(await held(store), island({ live: false, startedAt: NOW, ideas: 5, signIns: 2 }));
});

test("the channel timestamp only moves up, by write or by patch", async () => {
  const store = await storeWithPairing();
  const guard = { live: false, startedAt: 0 };
  assert.equal(await store.patchIsland(ID, guard, { lastTimestamp: 100 }), true);
  assert.equal(await store.patchIsland(ID, guard, { lastTimestamp: 90 }), true);
  assert.equal((await held(store)).lastTimestamp, 100);
  assert.equal(await store.setIsland(ID, guard, island({ lastTimestamp: 50 })), true);
  assert.equal((await held(store)).lastTimestamp, 100);
  assert.equal(await store.setIsland(ID, guard, island({ lastTimestamp: 150 })), true);
  assert.equal((await held(store)).lastTimestamp, 150);
});

test("a push registration changes only the tokens it carries", async () => {
  const store = await storeWithPairing();
  await store.setPush(ID, { startToken: "aa".repeat(32), deviceToken: "bb".repeat(32), activitiesEnabled: true });
  await store.setPush(ID, { activitiesEnabled: false });
  let pairing = await store.getPairing(ID);
  assert.deepEqual([pairing?.startToken, pairing?.deviceToken, pairing?.activitiesEnabled], ["aa".repeat(32), "bb".repeat(32), false]);
  await store.setPush(ID, { deviceToken: "cc".repeat(32), activitiesEnabled: true });
  pairing = await store.getPairing(ID);
  assert.deepEqual([pairing?.startToken, pairing?.deviceToken, pairing?.activitiesEnabled], ["aa".repeat(32), "cc".repeat(32), true]);
  await store.clearToken(ID, "startToken");
  assert.equal((await store.getPairing(ID))?.startToken, null);
});

test("the first channel stored for a pairing is the one kept, and a missing pairing has none", async () => {
  const store = await storeWithPairing();
  assert.equal(await store.setChannel(ID, "Y2hhbm5lbC1h"), "Y2hhbm5lbC1h");
  assert.equal(await store.setChannel(ID, "Y2hhbm5lbC1i"), "Y2hhbm5lbC1h");
  assert.equal(await store.setChannel("missing-pairing-id-0000", "Y2hhbm5lbC1j"), null);
});

test("a snapshot written to a pairing that does not exist is not stored", async () => {
  const store = new MemoryStore();
  assert.equal(await store.putSnapshot(ID, 1, Buffer.from("x")), null);
  assert.equal(await store.getSnapshot(ID), null);
});

test("the provider token comes back with the time it was issued", async () => {
  const store = new MemoryStore();
  let issued = 0;
  const request = (now: number, replacing?: string) => ({
    now,
    maxAgeMs: 50 * 60 * 1000,
    ...(replacing === undefined ? {} : { replacing }),
    issue: () => `token-${(issued += 1)}`,
  });
  assert.deepEqual(await store.providerToken(request(NOW)), { token: "token-1", issuedAt: NOW });
  assert.deepEqual(await store.providerToken(request(NOW + 49 * 60 * 1000)), { token: "token-1", issuedAt: NOW });
  assert.deepEqual(await store.providerToken(request(NOW + 49 * 60 * 1000, "token-1")), { token: "token-2", issuedAt: NOW + 49 * 60 * 1000 });
  assert.deepEqual(await store.providerToken(request(NOW + 50 * 60 * 1000, "token-1")), { token: "token-2", issuedAt: NOW + 49 * 60 * 1000 });
  assert.deepEqual(await store.providerToken(request(NOW + 99 * 60 * 1000)), { token: "token-3", issuedAt: NOW + 99 * 60 * 1000 });
});
