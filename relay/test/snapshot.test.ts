import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import test from "node:test";
import { active, asMac, asPhone, b64, startWorld, type World } from "./helpers.js";

const put = (world: World, id: string, revision: unknown, frame: unknown) =>
  asMac(world, { method: "PUT", path: `/v1/pairings/${id}/snapshot`, body: { revision, frame } });
const get = (world: World, id: string) => asPhone(world, { method: "GET", path: `/v1/pairings/${id}/snapshot` });

test("a snapshot is stored and the phone reads back its revision and frame", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const frame = randomBytes(500);

  const stored = await put(world, pairing.id, 1_763_900_000_000, b64(frame));
  assert.deepEqual([stored.status, stored.body], [200, { stored: true, revision: 1_763_900_000_000, phoneSeenAt: null }]);

  const read = await get(world, pairing.id);
  assert.equal(read.status, 200);
  assert.deepEqual(read.body, { revision: 1_763_900_000_000, frame: b64(frame), macSeenAt: world.clock.now });
});

test("reading before the Mac has stored a snapshot is 404 not_found", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  assert.equal((await world.store.getPairing(pairing.id))?.phoneSeenAt, null);
  const read = await get(world, pairing.id);
  assert.deepEqual([read.status, read.body], [404, { error: "not_found" }]);
  assert.equal((await world.store.getPairing(pairing.id))?.phoneSeenAt, world.clock.now);
});

test("only a revision above the stored one replaces the snapshot, and the answer names the revision now held", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  // [revision sent, frame sent, stored, revision held afterwards, frame held afterwards]
  const steps: [number, string, boolean, number, string][] = [
    [5, "five", true, 5, "five"],
    [5, "again", false, 5, "five"],
    [4, "older", false, 5, "five"],
    [0, "zero", false, 5, "five"],
    [6, "six", true, 6, "six"],
    [1_000_000, "late", true, 1_000_000, "late"],
    [999_999, "behind", false, 1_000_000, "late"],
  ];
  let phoneSeenAt: number | null = null;
  for (const [revision, frame, stored, held, heldFrame] of steps) {
    const result = await put(world, pairing.id, revision, b64(frame));
    assert.deepEqual(
      [result.status, result.body],
      [200, { stored, revision: held, phoneSeenAt }],
      `put revision ${revision}`,
    );
    const read = await get(world, pairing.id);
    assert.deepEqual([read.body?.["revision"], read.body?.["frame"]], [held, b64(heldFrame)], `after revision ${revision}`);
    // The phone's read just made is what later writes report.
    phoneSeenAt = world.clock.now;
  }
});

test("revision zero is accepted as the first snapshot", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const result = await put(world, pairing.id, 0, b64("zero"));
  assert.deepEqual([result.status, result.body], [200, { stored: true, revision: 0, phoneSeenAt: null }]);
});

test("a snapshot frame of 716,800 bytes is stored and one byte more is 413 too_large", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);

  const full = await put(world, pairing.id, 1, b64(Buffer.alloc(716_800, 1)));
  assert.deepEqual([full.status, full.body?.["stored"]], [200, true]);
  const read = await get(world, pairing.id);
  assert.equal((read.body?.["frame"] as string).length, b64(Buffer.alloc(716_800)).length);

  const over = await put(world, pairing.id, 2, b64(Buffer.alloc(716_801, 2)));
  assert.deepEqual([over.status, over.body], [413, { error: "too_large" }]);
  assert.equal((await world.store.getSnapshot(pairing.id))?.revision, 1);
});

test("a snapshot with a malformed revision or frame is 400 bad_request and stores nothing", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const bad: [unknown, unknown][] = [
    [undefined, b64("x")],
    ["5", b64("x")],
    [-1, b64("x")],
    [1.5, b64("x")],
    [null, b64("x")],
    [2 ** 60, b64("x")],
    [1, undefined],
    [1, ""],
    [1, "not base64!!"],
    [1, 7],
    [1, b64("x").slice(0, -1)],
  ];
  for (const [revision, frame] of bad) {
    const result = await put(world, pairing.id, revision, frame);
    assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }], JSON.stringify([revision, frame]));
  }
  assert.equal(await world.store.getSnapshot(pairing.id), null);
});

test("the phone's reads show the Mac the time it last looked, and a read with nothing stored counts too", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  assert.equal((await put(world, pairing.id, 1, b64("a"))).body?.["phoneSeenAt"], null);

  world.advance(90_000);
  assert.equal((await get(world, pairing.id)).status, 200);
  const seenAt = world.clock.now;
  world.advance(90_000);
  assert.equal((await put(world, pairing.id, 2, b64("b"))).body?.["phoneSeenAt"], seenAt);

  const listed = await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/decisions` });
  assert.equal(listed.body?.["phoneSeenAt"], seenAt);
});

test("the phone's seen time does not move on anything but a snapshot read", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  world.advance(1000);
  await asPhone(world, { method: "PUT", path: `/v1/pairings/${pairing.id}/push`, body: { activitiesEnabled: false } });
  assert.equal((await world.store.getPairing(pairing.id))?.phoneSeenAt, null);
});

test("the phone's seen time is written at most once in 30 seconds", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const seen = async () => (await world.store.getPairing(pairing.id))?.phoneSeenAt;
  const first = world.clock.now;
  assert.equal((await get(world, pairing.id)).status, 404);
  assert.equal(await seen(), first);

  world.advance(10_000);
  await get(world, pairing.id);
  world.advance(19_999);
  await get(world, pairing.id);
  assert.equal(await seen(), first);

  world.advance(1);
  await get(world, pairing.id);
  assert.equal(await seen(), world.clock.now);
});

test("any signed request from the Mac refreshes its seen time, and writes are at most one in 30 seconds", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const base = `/v1/pairings/${pairing.id}`;
  const seen = async () => (await world.store.getPairing(pairing.id))?.macSeenAt;
  const first = world.clock.now;
  assert.equal(await seen(), first);

  world.advance(10_000);
  await asMac(world, { method: "GET", path: `${base}/decisions` });
  assert.equal(await seen(), first);

  world.advance(19_999);
  await asMac(world, { method: "GET", path: `${base}/decisions` });
  assert.equal(await seen(), first);

  world.advance(1);
  await asMac(world, { method: "GET", path: `${base}/decisions` });
  assert.equal(await seen(), world.clock.now);

  const afterSnapshot = world.clock.now + 31_000;
  world.advance(31_000);
  await put(world, pairing.id, 1, b64("x"));
  assert.equal(await seen(), afterSnapshot);
});

test("a request the relay refuses does not refresh the Mac's seen time", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const before = (await world.store.getPairing(pairing.id))?.macSeenAt;
  world.advance(10 * 60 * 1000);
  await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/decisions`, corrupt: true });
  await asPhone(world, { method: "GET", path: `/v1/pairings/${pairing.id}/snapshot` });
  assert.equal((await world.store.getPairing(pairing.id))?.macSeenAt, before);
});

test("the Mac's seen time is what the phone reads as macSeenAt", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  await put(world, pairing.id, 1, b64("x"));
  world.advance(5 * 60 * 1000);
  await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/decisions` });
  const read = await get(world, pairing.id);
  assert.equal(read.body?.["macSeenAt"], world.clock.now);
});
