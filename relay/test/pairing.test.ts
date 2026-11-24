import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import test from "node:test";
import {
  ADMIN_TOKEN,
  DEVICE_TOKEN,
  START_TOKEN,
  active,
  asMac,
  asPhone,
  b64,
  call,
  confirm,
  enroll,
  enrolled,
  island,
  offer,
  registerPush,
  startWorld,
  welcome,
  type World,
} from "./helpers.js";

const BAD_REQUEST = { error: "bad_request" };

function createBody(world: World, overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    pairing: randomBytes(16).toString("base64url"),
    macSigning: b64(world.mac.publicKey),
    enrollmentHash: createHash("sha256").update("token").digest("hex"),
    expires: Math.floor(world.clock.now / 1000) + 300,
    ...overrides,
  };
}

const create = (world: World, body: unknown) =>
  call(world, { method: "POST", path: "/v1/pairings", bearer: ADMIN_TOKEN, body });

test("creating a pairing answers 201 and stores it as offered, with the Mac's key and the token's hash", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const body = createBody(world);
  const result = await create(world, body);
  assert.deepEqual([result.status, result.body], [201, {}]);

  const stored = await world.store.getPairing(body["pairing"] as string);
  assert.equal(stored?.state, "offered");
  assert.deepEqual(stored?.macSigning, world.mac.publicKey);
  assert.equal(stored?.enrollmentHash, body["enrollmentHash"]);
  assert.equal(stored?.expires, body["expires"]);
  assert.equal(stored?.phoneSigning, null);
  assert.equal(stored?.hello, null);
  assert.equal(stored?.welcome, null);
});

test("creating a pairing whose id exists is 409 conflict and changes nothing", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const body = createBody(world);
  assert.equal((await create(world, body)).status, 201);
  const again = await create(world, { ...body, enrollmentHash: "f".repeat(64) });
  assert.deepEqual([again.status, again.body], [409, { error: "conflict" }]);
  assert.equal((await world.store.getPairing(body["pairing"] as string))?.enrollmentHash, body["enrollmentHash"]);
});

test("creating a pairing validates every field", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const now = Math.floor(world.clock.now / 1000);
  const invalid: Record<string, unknown[]> = {
    pairing: [undefined, 7, "short", "a".repeat(65), "has/slash/in/the/id/xx", "has space in the id!!", "a".repeat(15) + "\n"],
    macSigning: [undefined, 7, "", b64(Buffer.alloc(31)), b64(Buffer.alloc(33)), "not base64!!", b64(Buffer.alloc(32)).slice(0, -1)],
    enrollmentHash: [undefined, 7, "", "a".repeat(63), "a".repeat(65), "A".repeat(64), "g".repeat(64)],
    expires: [undefined, "300", 1.5, 0, -5, now + 901, now + 3600, Number.MAX_SAFE_INTEGER, null],
  };
  for (const [field, values] of Object.entries(invalid)) {
    for (const value of values) {
      const body = createBody(world);
      if (value === undefined) delete body[field];
      else body[field] = value;
      const result = await create(world, body);
      assert.deepEqual([result.status, result.body], [400, BAD_REQUEST], `${field}: ${String(value)}`);
    }
  }
  for (const text of ["", "not json", "[]", "null", "7", '"x"']) {
    const result = await create(world, text);
    assert.deepEqual([result.status, result.body], [400, BAD_REQUEST], text);
  }
  assert.equal((await world.store.listPending()).length, 0);
});

test("an offer may expire at most 15 minutes ahead of the relay's clock", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const now = Math.floor(world.clock.now / 1000);
  const tooFar = await create(world, createBody(world, { expires: now + 901 }));
  assert.deepEqual([tooFar.status, tooFar.body], [400, BAD_REQUEST]);
  assert.equal((await create(world, createBody(world, { expires: now + 900 }))).status, 201);
});

test("a fifth pairing that is not yet active is 429 rate_limited, and an active one frees a place", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const first = await offer(world);
  for (let count = 1; count < 4; count += 1) await offer(world);
  const fifth = await create(world, createBody(world));
  assert.deepEqual([fifth.status, fifth.body], [429, { error: "rate_limited" }]);

  assert.equal((await enroll(world, first)).status, 204);
  assert.equal((await welcome(world, first.id)).status, 204);
  assert.equal((await confirm(world, first.id)).status, 204);
  assert.equal((await create(world, createBody(world))).status, 201);
  assert.equal((await create(world, createBody(world))).status, 429);
});

test("an id that exists is 409 even when the limit is reached", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const body = createBody(world);
  assert.equal((await create(world, body)).status, 201);
  for (let count = 1; count < 4; count += 1) await offer(world);
  assert.equal((await create(world, body)).status, 409);
});

test("a phone enrolls once with the token, and the Mac then reads the hello it left", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  const hello = randomBytes(300);

  const before = await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/hello` });
  assert.deepEqual([before.status, before.body], [404, { error: "not_found" }]);

  const result = await enroll(world, pairing, hello);
  assert.deepEqual([result.status, result.body], [204, null]);
  const stored = await world.store.getPairing(pairing.id);
  assert.equal(stored?.state, "enrolled");
  assert.deepEqual(stored?.phoneSigning, world.phone.publicKey);

  const read = await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/hello` });
  assert.deepEqual([read.status, read.body], [200, { hello: b64(hello) }]);
});

test("a second enrollment is 409 conflict and leaves the first phone's keys and hello", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  const firstHello = randomBytes(80);
  assert.equal((await enroll(world, pairing, firstHello)).status, 204);

  const other = await call(world, {
    method: "POST",
    path: `/v1/pairings/${pairing.id}/enroll`,
    bearer: pairing.token,
    body: { phoneSigning: b64(randomBytes(32)), hello: b64(randomBytes(80)) },
  });
  assert.deepEqual([other.status, other.body], [409, { error: "conflict" }]);
  const stored = await world.store.getPairing(pairing.id);
  assert.deepEqual(stored?.phoneSigning, world.phone.publicKey);
  assert.deepEqual(stored?.hello, firstHello);
});

test("enrolling after the offer expires is 410 expired and leaves the pairing as it was", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  const offered = await world.store.getPairing(pairing.id);

  world.advance(5 * 60 * 1000);
  const late = await enroll(world, pairing);
  assert.deepEqual([late.status, late.body], [410, { error: "expired" }]);
  assert.deepEqual(await world.store.getPairing(pairing.id), offered);
});

test("an offer can be enrolled until its last second, by the relay's clock", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  world.advance(5 * 60 * 1000 - 1);
  assert.equal((await enroll(world, pairing)).status, 204);
});

test("enrollment validates the phone's key and the hello, and refuses an oversize hello with 413", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  const path = `/v1/pairings/${pairing.id}/enroll`;
  const send = (body: unknown) => call(world, { method: "POST", path, bearer: pairing.token, body });
  const key = b64(world.phone.publicKey);

  for (const body of [
    {},
    { phoneSigning: key },
    { hello: b64("x") },
    { phoneSigning: b64(Buffer.alloc(31)), hello: b64("x") },
    { phoneSigning: key, hello: "" },
    { phoneSigning: key, hello: "not base64!!" },
    { phoneSigning: key, hello: 7 },
    "[]",
    "nope",
  ]) {
    const result = await send(body);
    assert.deepEqual([result.status, result.body], [400, BAD_REQUEST], JSON.stringify(body));
  }
  const tooLarge = await send({ phoneSigning: key, hello: b64(Buffer.alloc(2049)) });
  assert.deepEqual([tooLarge.status, tooLarge.body], [413, { error: "too_large" }]);
  assert.equal((await world.store.getPairing(pairing.id))?.state, "offered");
  assert.equal((await send({ phoneSigning: key, hello: b64(Buffer.alloc(2048)) })).status, 204);
});

test("the Mac cannot leave a welcome before a phone has enrolled", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  const result = await welcome(world, pairing.id);
  assert.deepEqual([result.status, result.body], [409, { error: "conflict" }]);
  assert.equal((await world.store.getPairing(pairing.id))?.welcome, null);
});

test("the phone is told 404 until the Mac leaves a welcome, then fetches it while the pairing is only enrolled", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  const path = `/v1/pairings/${pairing.id}/welcome`;

  const before = await asPhone(world, { method: "GET", path });
  assert.deepEqual([before.status, before.body], [404, { error: "not_found" }]);

  const sealed = randomBytes(96);
  assert.equal((await welcome(world, pairing.id, sealed)).status, 204);
  assert.equal((await world.store.getPairing(pairing.id))?.state, "enrolled");
  const after = await asPhone(world, { method: "GET", path });
  assert.deepEqual([after.status, after.body], [200, { welcome: b64(sealed) }]);
});

test("a phone that has not enrolled cannot fetch a welcome", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  const result = await asPhone(world, { method: "GET", path: `/v1/pairings/${pairing.id}/welcome` });
  assert.deepEqual([result.status, result.body], [401, { error: "unauthorized" }]);
});

test("while the pairing is enrolled every other signed phone route answers 403 not_confirmed", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  assert.equal((await welcome(world, pairing.id)).status, 204);
  const base = `/v1/pairings/${pairing.id}`;

  const attempts = [
    { method: "GET", path: `${base}/snapshot` },
    { method: "POST", path: `${base}/decisions`, body: { id: "6f1d7c1e-3a52-4f0e-9a4d-0a1b2c3d4e5f", frame: b64("x") } },
    { method: "PUT", path: `${base}/push`, body: { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: true } },
  ];
  for (const attempt of attempts) {
    const result = await asPhone(world, attempt);
    assert.deepEqual([result.status, result.body], [403, { error: "not_confirmed" }], `${attempt.method} ${attempt.path}`);
  }
  assert.equal((await world.store.getPairing(pairing.id))?.deviceToken, null);
});

test("a phone may delete the pairing while it is enrolled", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  const result = await asPhone(world, { method: "DELETE", path: `/v1/pairings/${pairing.id}` });
  assert.deepEqual([result.status, result.body], [204, null]);
  assert.equal(world.store.footprint(pairing.id).pairing, false);
});

test("the Mac's confirmation is refused with 409 until the pairing is enrolled and holds a welcome", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);

  const offered = await confirm(world, pairing.id);
  assert.deepEqual([offered.status, offered.body], [409, { error: "conflict" }]);

  assert.equal((await enroll(world, pairing)).status, 204);
  const withoutWelcome = await confirm(world, pairing.id);
  assert.deepEqual([withoutWelcome.status, withoutWelcome.body], [409, { error: "conflict" }]);
  assert.equal((await world.store.getPairing(pairing.id))?.state, "enrolled");

  assert.equal((await welcome(world, pairing.id)).status, 204);
  const confirmed = await confirm(world, pairing.id);
  assert.deepEqual([confirmed.status, confirmed.body], [204, null]);
  assert.equal((await world.store.getPairing(pairing.id))?.state, "active");
});

test("confirming a pairing that is already active is 409 conflict", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const again = await confirm(world, pairing.id);
  assert.deepEqual([again.status, again.body], [409, { error: "conflict" }]);
  assert.equal((await world.store.getPairing(pairing.id))?.state, "active");
});

test("a welcome of 256 bytes is stored, 257 is 413 too_large, and an empty or malformed one is 400", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  const path = `/v1/pairings/${pairing.id}/welcome`;
  const put = (body: unknown) => asMac(world, { method: "PUT", path, body });

  const tooLarge = await put({ welcome: b64(Buffer.alloc(257)) });
  assert.deepEqual([tooLarge.status, tooLarge.body], [413, { error: "too_large" }]);
  assert.equal((await world.store.getPairing(pairing.id))?.welcome, null);
  for (const body of [{}, { welcome: "" }, { welcome: "not base64!!" }, { welcome: 7 }, "[]", "nope"]) {
    const result = await put(body);
    assert.deepEqual([result.status, result.body], [400, BAD_REQUEST], JSON.stringify(body));
  }
  assert.equal((await put({ welcome: b64(Buffer.alloc(256, 3)) })).status, 204);
  assert.deepEqual((await world.store.getPairing(pairing.id))?.welcome, Buffer.alloc(256, 3));
});

test("a second welcome replaces the first while the pairing is enrolled, and none is accepted once it is active", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  assert.equal((await welcome(world, pairing.id, Buffer.from("first"))).status, 204);
  assert.equal((await welcome(world, pairing.id, Buffer.from("second"))).status, 204);
  assert.deepEqual((await world.store.getPairing(pairing.id))?.welcome, Buffer.from("second"));

  assert.equal((await confirm(world, pairing.id)).status, 204);
  const late = await welcome(world, pairing.id, Buffer.from("third"));
  assert.deepEqual([late.status, late.body], [409, { error: "conflict" }]);
  assert.deepEqual((await world.store.getPairing(pairing.id))?.welcome, Buffer.from("second"));
});

test("once the pairing is active the phone's routes open and the welcome can still be read", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  assert.equal((await welcome(world, pairing.id, Buffer.from("sealed"))).status, 204);
  assert.equal((await confirm(world, pairing.id)).status, 204);
  const base = `/v1/pairings/${pairing.id}`;

  assert.equal((await asPhone(world, { method: "GET", path: `${base}/snapshot` })).status, 404);
  await registerPush(world, pairing.id, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  assert.equal((await world.store.getPairing(pairing.id))?.deviceToken, DEVICE_TOKEN);
  const again = await asPhone(world, { method: "GET", path: `${base}/welcome` });
  assert.deepEqual([again.status, again.body], [200, { welcome: b64("sealed") }]);
});

test("the Mac's snapshot and island routes answer 409 conflict until the pairing is active", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  assert.equal((await welcome(world, pairing.id)).status, 204);
  const base = `/v1/pairings/${pairing.id}`;
  const snapshot = await asMac(world, { method: "PUT", path: `${base}/snapshot`, body: { revision: 1, frame: b64("x") } });
  const command = await island(world, pairing.id, "start", 1, 0);
  assert.deepEqual([snapshot.status, snapshot.body], [409, { error: "conflict" }]);
  assert.deepEqual([command.status, command.body], [409, { error: "conflict" }]);
  assert.equal(await world.store.getSnapshot(pairing.id), null);
  assert.equal(world.apple.calls.length, 0);
});

test("deleting a pairing removes the pairing, its snapshot, decisions, and nonces, and releases its channel", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const base = `/v1/pairings/${pairing.id}`;
  await registerPush(world, pairing.id, { startToken: START_TOKEN, deviceToken: DEVICE_TOKEN, activitiesEnabled: true });
  assert.equal((await island(world, pairing.id, "start", 2, 0)).status, 200);
  assert.equal((await asMac(world, { method: "PUT", path: `${base}/snapshot`, body: { revision: 1, frame: b64("frame") } })).status, 200);
  assert.equal(
    (await asPhone(world, { method: "POST", path: `${base}/decisions`, body: { id: "6f1d7c1e-3a52-4f0e-9a4d-0a1b2c3d4e5f", frame: b64("d") } })).status,
    204,
  );
  const held = await world.store.getPairing(pairing.id);
  assert.notEqual(held?.channelId, null);
  assert.deepEqual(world.store.footprint(pairing.id).snapshot, true);
  assert.equal(world.store.footprint(pairing.id).decisions, 1);
  assert.ok(world.store.footprint(pairing.id).nonces > 0);

  const result = await asMac(world, { method: "DELETE", path: base });
  assert.deepEqual([result.status, result.body], [204, null]);
  assert.deepEqual(world.store.footprint(pairing.id), { pairing: false, snapshot: false, decisions: 0, nonces: 0 });

  const release = world.apple.calls.filter((entry) => entry.method === "DELETE");
  assert.equal(release.length, 1);
  assert.equal(release[0]?.path, "/1/apps/com.supervisor.companion/channels");
  assert.equal(release[0]?.headers["apns-channel-id"], held?.channelId);

  const after = await asMac(world, { method: "GET", path: `${base}/decisions` });
  assert.deepEqual([after.status, after.body], [401, { error: "unauthorized" }]);
});

test("deleting a pairing that never had a channel makes no request to Apple", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  assert.equal((await asPhone(world, { method: "DELETE", path: `/v1/pairings/${pairing.id}` })).status, 204);
  assert.equal(world.apple.calls.length, 0);
});

test("a pairing is deleted even when Apple refuses to release its channel", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  await registerPush(world, pairing.id, { startToken: START_TOKEN, deviceToken: null, activitiesEnabled: true });
  assert.equal((await island(world, pairing.id, "start", 1, 0)).status, 200);
  world.apple.respond = (entry) => (entry.method === "DELETE" ? { status: 500 } : { status: 200 });

  assert.equal((await asMac(world, { method: "DELETE", path: `/v1/pairings/${pairing.id}` })).status, 204);
  assert.equal(world.store.footprint(pairing.id).pairing, false);
  assert.ok(world.logs.some((entry) => entry.event === "channel_release_failed" && entry.fields["status"] === 500));
});
