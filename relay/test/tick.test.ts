import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";
import {
  BUNDLE,
  DEVICE_TOKEN,
  HOUR,
  MINUTE,
  START_TOKEN,
  T0,
  active,
  asMac,
  b64,
  enroll,
  enrolled,
  island,
  offer,
  registerPush,
  startWorld,
  tick,
  welcome,
  type World,
} from "./helpers.js";

const BROADCASTS = `/4/broadcasts/apps/${BUNDLE}`;
const SECOND = 1000;
const SECONDS = T0 / 1000;

async function started(world: World, ideas = 3, signIns = 1): Promise<string> {
  const pairing = await active(world);
  await registerPush(world, pairing.id, { startToken: START_TOKEN, deviceToken: DEVICE_TOKEN, activitiesEnabled: true });
  assert.deepEqual((await island(world, pairing.id, "start", ideas, signIns)).body, { delivered: "activity" });
  return pairing.id;
}

const channelPushes = (world: World) =>
  world.apple.to(BROADCASTS).map((call) => (call.body as { aps: Record<string, unknown> }).aps);

const asleepFlags = (world: World) =>
  channelPushes(world).map((aps) => (aps["content-state"] as { macAsleep: boolean }).macAsleep);

test("a tick finds a Mac silent for 5 minutes and tells the phone it is asleep, exactly once", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world, 3, 1);
  world.apple.calls.length = 0;

  world.advance(5 * MINUTE - SECOND);
  assert.equal((await tick(world)).status, 204);
  assert.equal(world.apple.calls.length, 0);
  assert.equal((await world.store.getPairing(id))?.island.asleep, false);

  world.advance(SECOND);
  const result = await tick(world);
  assert.deepEqual([result.status, result.body], [204, null]);
  assert.equal(world.apple.calls.length, 1);
  const [push] = world.apple.calls;
  assert.equal(push?.method, "POST");
  assert.equal(push?.path, BROADCASTS);
  assert.equal(push?.headers["apns-priority"], "5");
  assert.equal(push?.headers["apns-push-type"], "liveactivity");
  assert.equal(push?.headers["apns-channel-id"], "Y2hhbm5lbC01");
  assert.deepEqual(push?.body, {
    aps: {
      timestamp: SECONDS + 300,
      event: "update",
      "content-state": { ideas: 3, signIns: 1, macAsleep: true },
    },
  });
  assert.equal((await world.store.getPairing(id))?.island.asleep, true);

  world.advance(MINUTE);
  await tick(world);
  world.advance(HOUR);
  await tick(world);
  assert.equal(world.apple.calls.length, 1);
});

test("a request from the Mac makes no push, even when the phone has been told the Mac is asleep", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world, 3, 1);
  world.advance(5 * MINUTE);
  await tick(world);
  world.apple.calls.length = 0;
  world.advance(MINUTE);
  const base = `/v1/pairings/${id}`;

  assert.equal((await asMac(world, { method: "GET", path: `${base}/decisions` })).status, 200);
  assert.equal((await asMac(world, { method: "PUT", path: `${base}/snapshot`, body: { revision: 1, frame: b64("x") } })).status, 200);
  assert.equal((await asMac(world, { method: "DELETE", path: `${base}/decisions/${randomUUID()}` })).status, 204);
  assert.equal((await asMac(world, { method: "GET", path: `${base}/hello` })).status, 200);
  assert.equal(world.apple.calls.length, 0);
  const stored = await world.store.getPairing(id);
  assert.equal(stored?.island.asleep, true);
  assert.equal(stored?.macSeenAt, world.clock.now);
});

test("the first tick after the Mac is heard from again tells the phone it is back, once", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world, 3, 1);
  world.advance(5 * MINUTE);
  await tick(world);
  world.apple.calls.length = 0;
  world.advance(MINUTE);
  assert.equal((await asMac(world, { method: "GET", path: `/v1/pairings/${id}/decisions` })).status, 200);

  world.advance(MINUTE);
  assert.equal((await tick(world)).status, 204);
  assert.equal(world.apple.calls.length, 1);
  assert.equal(world.apple.calls[0]?.path, BROADCASTS);
  assert.equal(world.apple.calls[0]?.headers["apns-priority"], "5");
  assert.deepEqual(world.apple.calls[0]?.body, {
    aps: {
      timestamp: SECONDS + 5 * 60 + 2 * 60,
      event: "update",
      "content-state": { ideas: 3, signIns: 1, macAsleep: false },
    },
  });
  assert.equal((await world.store.getPairing(id))?.island.asleep, false);

  await tick(world);
  world.advance(MINUTE);
  await asMac(world, { method: "GET", path: `/v1/pairings/${id}/decisions` });
  await tick(world);
  assert.equal(world.apple.calls.length, 1);
});

test("a tick does not tell the phone the Mac is back while the Mac is still silent", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  await started(world);
  world.advance(5 * MINUTE);
  await tick(world);
  world.advance(10 * MINUTE);
  await tick(world);
  assert.deepEqual(asleepFlags(world), [true]);
});

test("after the Mac is back, the next 5 minutes of silence mark it asleep again", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world);
  world.advance(5 * MINUTE);
  await tick(world);
  world.advance(30 * SECOND);
  await asMac(world, { method: "GET", path: `/v1/pairings/${id}/decisions` });
  world.advance(30 * SECOND);
  await tick(world);
  assert.deepEqual(asleepFlags(world), [true, false]);

  // The Mac was last heard at 5:30; it is silent for 5 minutes at 10:30.
  world.advance(4 * MINUTE + 29 * SECOND);
  await tick(world);
  assert.equal(channelPushes(world).length, 2);
  world.advance(SECOND);
  await tick(world);
  assert.deepEqual(asleepFlags(world), [true, false, true]);
});

test("any request from the Mac within 5 minutes keeps it from being marked asleep", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world);
  world.apple.calls.length = 0;
  for (let minutes = 0; minutes < 6; minutes += 1) {
    world.advance(4 * MINUTE);
    await asMac(world, { method: "GET", path: `/v1/pairings/${id}/decisions` });
    await tick(world);
  }
  assert.equal(world.apple.calls.length, 0);
});

test("an island command from the Mac clears the asleep mark in its own push, and the next tick adds nothing", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world, 3, 1);
  world.advance(5 * MINUTE);
  await tick(world);
  world.apple.calls.length = 0;

  const result = await island(world, id, "update", 5, 2);
  assert.deepEqual([result.status, result.body], [200, { delivered: "activity" }]);
  assert.equal(world.apple.calls.length, 1);
  assert.deepEqual((world.apple.calls[0]?.body as { aps: Record<string, unknown> }).aps["content-state"], {
    ideas: 5,
    signIns: 2,
    macAsleep: false,
  });
  assert.equal((await world.store.getPairing(id))?.island.asleep, false);

  world.advance(MINUTE);
  await tick(world);
  assert.equal(world.apple.calls.length, 1);
});

test("a presence push Apple refuses leaves the flag as it was, and the next tick tries again", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world);
  world.advance(5 * MINUTE);
  world.apple.calls.length = 0;
  world.apple.respond = () => ({ status: 500 });

  assert.equal((await tick(world)).status, 204);
  assert.equal(world.apple.calls.length, 1);
  assert.equal((await world.store.getPairing(id))?.island.asleep, false);
  assert.ok(world.logs.some((entry) => entry.event === "presence_push_failed" && entry.fields["status"] === 500));

  world.apple.respond = () => ({ status: 200 });
  world.advance(MINUTE);
  await tick(world);
  assert.equal(world.apple.calls.length, 2);
  assert.equal((await world.store.getPairing(id))?.island.asleep, true);

  // And the same for the push that says the Mac is back.
  world.advance(MINUTE);
  await asMac(world, { method: "GET", path: `/v1/pairings/${id}/decisions` });
  world.apple.respond = () => ({ status: 500 });
  await tick(world);
  assert.equal(world.apple.calls.length, 3);
  assert.equal((await world.store.getPairing(id))?.island.asleep, true);
  world.apple.respond = () => ({ status: 200 });
  await tick(world);
  assert.equal(world.apple.calls.length, 4);
  assert.equal((await world.store.getPairing(id))?.island.asleep, false);
});

test("presence pushes are stamped above the last push to the channel", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world);
  const held = await world.store.getPairing(id);
  assert.ok(held);
  await world.store.patchIsland(id, { live: true, startedAt: held.island.startedAt }, { lastTimestamp: SECONDS + 10_000 });
  world.advance(5 * MINUTE);
  await tick(world);

  assert.equal((channelPushes(world).at(-1) as { timestamp: number }).timestamp, SECONDS + 10_001);
  assert.equal((await world.store.getPairing(id))?.island.lastTimestamp, SECONDS + 10_001);
});

test("a tick says nothing for a pairing with no live activity, before the first start or after an end", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const idle = await active(world);
  await registerPush(world, idle.id, { startToken: START_TOKEN, deviceToken: DEVICE_TOKEN, activitiesEnabled: true });
  const ended = await started(world);
  assert.equal((await island(world, ended, "end", 0, 0)).status, 200);
  world.apple.calls.length = 0;

  world.advance(2 * HOUR);
  await tick(world);
  assert.equal(world.apple.calls.length, 0);
  assert.equal((await world.store.getPairing(idle.id))?.island.asleep, false);
  assert.equal((await world.store.getPairing(ended))?.island.asleep, false);
});

test("a tick retires an activity iOS has ended after 8 hours, without a push, and later updates are badge-only", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world);
  world.advance(5 * MINUTE);
  await tick(world);
  world.apple.calls.length = 0;

  world.advance(8 * HOUR);
  assert.equal((await tick(world)).status, 204);
  assert.equal(world.apple.calls.length, 0);
  const stored = await world.store.getPairing(id);
  assert.deepEqual([stored?.island.live, stored?.island.asleep], [false, false]);

  world.advance(5 * MINUTE);
  await tick(world);
  assert.equal(world.apple.calls.length, 0);
  assert.deepEqual((await island(world, id, "update", 1, 0)).body, { delivered: "alert" });
});

test("a failure on one pairing does not stop the tick for the others", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const first = await started(world);
  const second = await started(world);
  const firstChannel = (await world.store.getPairing(first))?.channelId;
  assert.notEqual(firstChannel, (await world.store.getPairing(second))?.channelId);
  world.advance(5 * MINUTE);
  world.apple.respond = (call) => (call.headers["apns-channel-id"] === firstChannel ? { status: 500 } : { status: 200 });

  assert.equal((await tick(world)).status, 204);
  assert.equal((await world.store.getPairing(first))?.island.asleep, false);
  assert.equal((await world.store.getPairing(second))?.island.asleep, true);
});

test("a tick cannot overwrite a start that landed after it read the activity", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world, 3, 1);
  world.advance(8 * HOUR + MINUTE);
  const retiredAt = (await world.store.getPairing(id))?.island.startedAt;

  // The Mac's start arrives between the tick's read and its write.
  const patch = world.store.patchIsland.bind(world.store);
  let landed = false;
  world.store.patchIsland = async (pairing, guard, change) => {
    if (!landed) {
      landed = true;
      assert.deepEqual((await island(world, pairing, "start", 2, 0)).body, { delivered: "activity" });
    }
    return patch(pairing, guard, change);
  };

  assert.equal((await tick(world)).status, 204);
  const stored = await world.store.getPairing(id);
  assert.equal(stored?.island.live, true);
  assert.equal(stored?.island.startedAt, world.clock.now);
  assert.notEqual(stored?.island.startedAt, retiredAt);
  assert.deepEqual([stored?.island.ideas, stored?.island.signIns], [2, 0]);
  assert.ok(world.logs.some((entry) => entry.event === "island_changed"));
});

test("an island command cannot overwrite what a tick wrote after the command read the island", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await started(world, 3, 1);
  world.advance(8 * HOUR + MINUTE);
  const startedAt = (await world.store.getPairing(id))?.island.startedAt ?? 0;

  // The tick retires the activity between the command's read and its write.
  const set = world.store.setIsland.bind(world.store);
  let writes = 0;
  world.store.setIsland = async (pairing, guard, next) => {
    writes += 1;
    if (writes === 1) {
      assert.equal(await world.store.patchIsland(pairing, { live: true, startedAt }, { live: false, asleep: false }), true);
    }
    return set(pairing, guard, next);
  };

  assert.deepEqual((await island(world, id, "update", 7, 4)).body, { delivered: "alert" });
  const stored = await world.store.getPairing(id);
  assert.equal(writes, 2, "the refused write is applied again to what the tick left");
  assert.equal(stored?.island.live, false, "an update does not bring a retired activity back");
  assert.deepEqual([stored?.island.ideas, stored?.island.signIns], [7, 4]);
});

test("a tick deletes pairings still not active 15 minutes after they were created, and no others", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const staleOffer = await offer(world);
  const staleEnrolled = await enrolled(world);
  const confirmed = await active(world);
  world.advance(14 * MINUTE);
  const younger = await offer(world);

  world.advance(MINUTE - SECOND);
  assert.equal((await tick(world)).status, 204);
  for (const pairing of [staleOffer, staleEnrolled, confirmed, younger]) {
    assert.equal(world.store.footprint(pairing.id).pairing, true);
  }

  world.advance(SECOND);
  assert.equal((await tick(world)).status, 204);
  assert.equal(world.store.footprint(staleOffer.id).pairing, false);
  assert.equal(world.store.footprint(staleEnrolled.id).pairing, false);
  assert.equal(world.store.footprint(confirmed.id).pairing, true);
  assert.equal(world.store.footprint(younger.id).pairing, true);
  assert.equal(world.apple.calls.length, 0);

  world.advance(14 * MINUTE);
  await tick(world);
  assert.equal(world.store.footprint(younger.id).pairing, false);
  assert.equal(world.store.footprint(confirmed.id).pairing, true);
});

test("a pairing a tick deleted is gone for its devices and its token", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  world.advance(15 * MINUTE);
  await tick(world);

  const hello = await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/hello` });
  assert.deepEqual([hello.status, hello.body], [401, { error: "unauthorized" }]);
  const late = await enroll(world, pairing);
  assert.deepEqual([late.status, late.body], [401, { error: "unauthorized" }]);
});

test("a pairing that was confirmed just before the tick is kept", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  world.advance(14 * MINUTE + 59 * SECOND);
  assert.equal((await welcome(world, pairing.id)).status, 204);
  const confirmed = await asMac(world, { method: "POST", path: `/v1/pairings/${pairing.id}/confirm` });
  assert.equal(confirmed.status, 204);
  world.advance(MINUTE);
  await tick(world);
  assert.equal(world.store.footprint(pairing.id).pairing, true);
});

test("a tick with nothing to do is 204", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const result = await tick(world);
  assert.deepEqual([result.status, result.body], [204, null]);
});
