import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";
import { active, asMac, asPhone, b64, startWorld, type World } from "./helpers.js";

const post = (world: World, pairing: string, id: unknown, frame: unknown) =>
  asPhone(world, { method: "POST", path: `/v1/pairings/${pairing}/decisions`, body: { id, frame } });
const list = (world: World, pairing: string) =>
  asMac(world, { method: "GET", path: `/v1/pairings/${pairing}/decisions` });
const remove = (world: World, pairing: string, id: string) =>
  asMac(world, { method: "DELETE", path: `/v1/pairings/${pairing}/decisions/${id}` });

interface Listed {
  decisions: { id: string; frame: string }[];
  phoneSeenAt: number | null;
}

test("a decision the phone posts is listed for the Mac with its frame, and nothing is listed before", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  assert.deepEqual((await list(world, pairing.id)).body, { decisions: [], phoneSeenAt: null });

  const id = randomUUID();
  const posted = await post(world, pairing.id, id, b64("sealed decision"));
  assert.deepEqual([posted.status, posted.body], [204, null]);
  assert.deepEqual((await list(world, pairing.id)).body, {
    decisions: [{ id, frame: b64("sealed decision") }],
    phoneSeenAt: null,
  });
});

test("posting an id that is already queued is 204 and keeps the first frame", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const id = randomUUID();
  assert.equal((await post(world, pairing.id, id, b64("first"))).status, 204);
  const again = await post(world, pairing.id, id, b64("second"));
  assert.deepEqual([again.status, again.body], [204, null]);
  assert.deepEqual((await list(world, pairing.id)).body?.["decisions"], [{ id, frame: b64("first") }]);
});

test("a decision id is one id whatever its letter case, and is listed in lowercase", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const id = randomUUID();
  assert.equal((await post(world, pairing.id, id.toUpperCase(), b64("upper"))).status, 204);
  assert.equal((await post(world, pairing.id, id, b64("lower"))).status, 204);
  assert.deepEqual((await list(world, pairing.id)).body?.["decisions"], [{ id, frame: b64("upper") }]);
  assert.equal((await remove(world, pairing.id, id.toUpperCase())).status, 204);
  assert.deepEqual((await list(world, pairing.id)).body?.["decisions"], []);
});

test("a 51st queued decision is 429 rate_limited, and reposting a queued one is still 204", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const ids = Array.from({ length: 50 }, () => randomUUID());
  for (const id of ids) assert.equal((await post(world, pairing.id, id, b64("d"))).status, 204);

  const over = await post(world, pairing.id, randomUUID(), b64("d"));
  assert.deepEqual([over.status, over.body], [429, { error: "rate_limited" }]);
  assert.equal((await post(world, pairing.id, ids[7], b64("d"))).status, 204);

  assert.equal((await remove(world, pairing.id, ids[0] ?? "")).status, 204);
  assert.equal((await post(world, pairing.id, randomUUID(), b64("d"))).status, 204);
  assert.equal((await post(world, pairing.id, randomUUID(), b64("d"))).status, 429);
});

test("decisions are listed oldest first, 20 at a time, and deleting the oldest brings up the next", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const ids: string[] = [];
  for (let n = 0; n < 25; n += 1) {
    const id = randomUUID();
    ids.push(id);
    assert.equal((await post(world, pairing.id, id, b64(`decision ${n}`))).status, 204);
    world.advance(1000);
  }

  const first = (await list(world, pairing.id)).body as unknown as Listed;
  assert.deepEqual(first.decisions.map((entry) => entry.id), ids.slice(0, 20));
  assert.equal(first.decisions[0]?.frame, b64("decision 0"));

  for (const entry of first.decisions.slice(0, 10)) assert.equal((await remove(world, pairing.id, entry.id)).status, 204);
  const second = (await list(world, pairing.id)).body as unknown as Listed;
  assert.deepEqual(second.decisions.map((entry) => entry.id), ids.slice(10, 25));
});

test("decisions that arrived in the same millisecond are listed by id, not by the order they were posted", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const ascending = Array.from({ length: 6 }, () => randomUUID()).sort();
  for (const id of [...ascending].reverse()) assert.equal((await post(world, pairing.id, id, b64("d"))).status, 204);
  const listed = (await list(world, pairing.id)).body as unknown as Listed;
  assert.deepEqual(listed.decisions.map((entry) => entry.id), ascending);
});

test("decisions are listed by the millisecond they arrived before their ids", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const [late, early, earliest] = ["ffffffff-0000-4000-8000-000000000000", "00000000-0000-4000-8000-000000000001", "88888888-0000-4000-8000-000000000002"];
  assert.equal((await post(world, pairing.id, earliest, b64("a"))).status, 204);
  world.advance(1);
  assert.equal((await post(world, pairing.id, late, b64("b"))).status, 204);
  assert.equal((await post(world, pairing.id, early, b64("c"))).status, 204);
  world.advance(1);
  assert.equal((await post(world, pairing.id, "00000000-0000-4000-8000-000000000000", b64("d"))).status, 204);
  const listed = (await list(world, pairing.id)).body as unknown as Listed;
  assert.deepEqual(listed.decisions.map((entry) => entry.id), [
    earliest,
    early,
    late,
    "00000000-0000-4000-8000-000000000000",
  ]);
});

test("deleting a decision is 204 whether or not it exists and removes only that one", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const [kept, gone] = [randomUUID(), randomUUID()];
  await post(world, pairing.id, kept, b64("kept"));
  await post(world, pairing.id, gone, b64("gone"));

  assert.equal((await remove(world, pairing.id, gone)).status, 204);
  assert.equal((await remove(world, pairing.id, gone)).status, 204);
  assert.equal((await remove(world, pairing.id, randomUUID())).status, 204);
  assert.deepEqual((await list(world, pairing.id)).body?.["decisions"], [{ id: kept, frame: b64("kept") }]);
});

test("a deleted decision's id can be queued again", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const id = randomUUID();
  await post(world, pairing.id, id, b64("first"));
  await remove(world, pairing.id, id);
  assert.equal((await post(world, pairing.id, id, b64("second"))).status, 204);
  assert.deepEqual((await list(world, pairing.id)).body?.["decisions"], [{ id, frame: b64("second") }]);
});

test("a decision frame of 8,192 bytes is queued and one byte more is 413 too_large", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  assert.equal((await post(world, pairing.id, randomUUID(), b64(Buffer.alloc(8192, 1)))).status, 204);
  const over = await post(world, pairing.id, randomUUID(), b64(Buffer.alloc(8193, 1)));
  assert.deepEqual([over.status, over.body], [413, { error: "too_large" }]);
  assert.equal(((await list(world, pairing.id)).body as unknown as Listed).decisions.length, 1);
});

test("a decision with a malformed id or frame is 400 bad_request and queues nothing", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const good = randomUUID();
  const bad: [unknown, unknown][] = [
    [undefined, b64("x")],
    [7, b64("x")],
    ["", b64("x")],
    ["not-a-uuid", b64("x")],
    [`${good}0`, b64("x")],
    [good.slice(1), b64("x")],
    [`${good}\n`, b64("x")],
    [good.replaceAll("-", ""), b64("x")],
    [good.replace(/.$/, "g"), b64("x")],
    [good, undefined],
    [good, ""],
    [good, "not base64!!"],
    [good, 7],
  ];
  for (const [id, frame] of bad) {
    const result = await post(world, pairing.id, id, frame);
    assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }], JSON.stringify([id, frame]));
  }
  assert.deepEqual((await list(world, pairing.id)).body?.["decisions"], []);
});

test("a queued decision is dropped from the list and the count after 14 days", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const old = randomUUID();
  await post(world, pairing.id, old, b64("old"));

  world.advance(14 * 24 * 60 * 60 * 1000 - 1);
  assert.equal(((await list(world, pairing.id)).body as unknown as Listed).decisions.length, 1);
  world.advance(1);
  assert.deepEqual((await list(world, pairing.id)).body?.["decisions"], []);

  const ids = Array.from({ length: 50 }, () => randomUUID());
  for (const id of ids) assert.equal((await post(world, pairing.id, id, b64("d"))).status, 204);
});
