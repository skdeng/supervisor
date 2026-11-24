import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import test from "node:test";
import { REQUEST_TIMEOUT_MS, createApns } from "../src/apns.js";
import {
  BUNDLE,
  DEVICE_TOKEN,
  HOUR,
  MINUTE,
  START_TOKEN,
  T0,
  active,
  asMac,
  asPhone,
  decodeProviderToken,
  enrolled,
  island,
  registerPush,
  startWorld,
  type AppleCall,
  type World,
} from "./helpers.js";

const SECONDS = T0 / 1000;
const ACTIVITY_ALERT = { title: { "loc-key": "WAITING_ALERT_TITLE" }, body: { "loc-key": "WAITING_ALERT_BODY" } };
const DEVICE_ALERT = { "title-loc-key": "WAITING_ALERT_TITLE", "loc-key": "WAITING_ALERT_BODY" };
const CHANNELS = `/1/apps/${BUNDLE}/channels`;
const BROADCASTS = `/4/broadcasts/apps/${BUNDLE}`;
const BEARER = /^bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/;

async function paired(
  world: World,
  push: { startToken: string | null; deviceToken: string | null; activitiesEnabled: boolean },
): Promise<string> {
  const pairing = await active(world);
  await registerPush(world, pairing.id, push);
  return pairing.id;
}

const withActivities = { startToken: START_TOKEN, deviceToken: DEVICE_TOKEN, activitiesEnabled: true };

/** The headers of a call that carry an `apns-` name, plus the authorization shape. */
function applePushHeaders(call: AppleCall): Record<string, unknown> {
  const picked: Record<string, unknown> = {};
  for (const [name, value] of Object.entries(call.headers)) {
    if (name.startsWith("apns-")) picked[name] = value;
  }
  assert.match(String(call.headers["authorization"]), BEARER);
  return picked;
}

test("start with a start token creates the channel, then push-to-starts with it and a localized alert", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);

  const result = await island(world, id, "start", 3, 1);
  assert.deepEqual([result.status, result.body], [200, { delivered: "activity" }]);
  assert.equal(world.apple.calls.length, 2);

  const [create, start] = world.apple.calls;
  assert.equal(create?.method, "POST");
  assert.equal(create?.path, CHANNELS);
  assert.deepEqual(create?.body, { "message-storage-policy": 1, "push-type": "LiveActivity" });
  assert.match(String(create?.headers["authorization"]), BEARER);

  const channel = (await world.store.getPairing(id))?.channelId;
  assert.equal(channel, "Y2hhbm5lbC01");
  assert.equal(start?.method, "POST");
  assert.equal(start?.path, `/3/device/${START_TOKEN}`);
  assert.deepEqual(applePushHeaders(start as AppleCall), {
    "apns-push-type": "liveactivity",
    "apns-topic": `${BUNDLE}.push-type.liveactivity`,
    "apns-priority": "10",
  });
  assert.deepEqual(start?.body, {
    aps: {
      timestamp: SECONDS,
      event: "start",
      "content-state": { ideas: 3, signIns: 1, macAsleep: false },
      "attributes-type": "WaitingAttributes",
      attributes: {},
      alert: ACTIVITY_ALERT,
      "input-push-channel": channel,
    },
  });

  const stored = await world.store.getPairing(id);
  assert.deepEqual(stored?.island, { live: true, startedAt: T0, ideas: 3, signIns: 1, asleep: false, lastTimestamp: SECONDS });
});

test("the broadcast channel is created on first use and reused by later starts", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  assert.equal((await island(world, id, "start", 1, 0)).status, 200);
  assert.equal((await island(world, id, "end", 0, 0)).status, 200);
  assert.equal((await island(world, id, "start", 2, 0)).status, 200);

  assert.equal(world.apple.to(CHANNELS).length, 1);
  const starts = world.apple.to(`/3/device/${START_TOKEN}`);
  assert.equal(starts.length, 2);
  const inputs = starts.map((call) => (call.body as { aps: Record<string, unknown> }).aps["input-push-channel"]);
  assert.equal(inputs[0], inputs[1]);
});

test("update while an activity is live is a channel update at priority 5 and touches no device", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  world.apple.calls.length = 0;
  world.advance(MINUTE);

  const result = await island(world, id, "update", 2, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "activity" }]);
  assert.equal(world.apple.calls.length, 1);
  const [update] = world.apple.calls;
  assert.equal(update?.method, "POST");
  assert.equal(update?.path, BROADCASTS);
  assert.deepEqual(applePushHeaders(update as AppleCall), {
    "apns-channel-id": "Y2hhbm5lbC01",
    "apns-push-type": "liveactivity",
    "apns-priority": "5",
    "apns-expiration": String(SECONDS + 60 + 3600),
  });
  assert.deepEqual(update?.body, {
    aps: {
      timestamp: SECONDS + 60,
      event: "update",
      "content-state": { ideas: 2, signIns: 0, macAsleep: false },
    },
  });
  assert.deepEqual((await world.store.getPairing(id))?.island, {
    live: true,
    startedAt: T0,
    ideas: 2,
    signIns: 0,
    asleep: false,
    lastTimestamp: SECONDS + 60,
  });
});

test("end while an activity is live is a channel end dismissed at once, then a badge clear", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  world.apple.calls.length = 0;
  world.advance(2 * MINUTE);

  const result = await island(world, id, "end", 0, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "activity" }]);
  assert.equal(world.apple.calls.length, 2);
  const [end, badge] = world.apple.calls;

  assert.equal(end?.method, "POST");
  assert.equal(end?.path, BROADCASTS);
  assert.deepEqual(applePushHeaders(end as AppleCall), {
    "apns-channel-id": "Y2hhbm5lbC01",
    "apns-push-type": "liveactivity",
    "apns-priority": "10",
    "apns-expiration": String(SECONDS + 120 + 3600),
  });
  assert.deepEqual(end?.body, {
    aps: {
      timestamp: SECONDS + 120,
      event: "end",
      "content-state": { ideas: 0, signIns: 0, macAsleep: false },
      "dismissal-date": SECONDS + 120,
    },
  });

  assert.equal(badge?.path, `/3/device/${DEVICE_TOKEN}`);
  assert.deepEqual(applePushHeaders(badge as AppleCall), {
    "apns-push-type": "alert",
    "apns-topic": BUNDLE,
    "apns-priority": "5",
  });
  assert.deepEqual(badge?.body, { aps: { badge: 0 } });
  assert.equal((await world.store.getPairing(id))?.island.live, false);
});

test("a badge-clear that fails after a channel end does not fail the command", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  world.apple.respond = (call) => (call.path.startsWith("/3/device/") ? { status: 500 } : { status: 200 });

  const result = await island(world, id, "end", 0, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "activity" }]);
  assert.equal((await world.store.getPairing(id))?.island.live, false);
});

test("with a start token but no live activity, update is a badge-only push and end clears the badge", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);

  const update = await island(world, id, "update", 4, 2);
  assert.deepEqual([update.status, update.body], [200, { delivered: "alert" }]);
  assert.equal(world.apple.calls.length, 1);
  assert.equal(world.apple.calls[0]?.path, `/3/device/${DEVICE_TOKEN}`);
  assert.deepEqual(applePushHeaders(world.apple.calls[0] as AppleCall), {
    "apns-push-type": "alert",
    "apns-topic": BUNDLE,
    "apns-priority": "5",
  });
  assert.deepEqual(world.apple.calls[0]?.body, { aps: { badge: 4 } });

  const end = await island(world, id, "end", 0, 0);
  assert.deepEqual([end.status, end.body], [200, { delivered: "alert" }]);
  assert.deepEqual(world.apple.calls[1]?.body, { aps: { badge: 0 } });
  assert.equal(world.apple.to(CHANNELS).length, 0);
  assert.equal(world.apple.to(BROADCASTS).length, 0);
});

test("after an activity's 8 hours the relay no longer treats it as live", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 1, 0);
  world.advance(8 * HOUR - 1);
  assert.deepEqual((await island(world, id, "update", 2, 0)).body, { delivered: "activity" });

  world.advance(1 + MINUTE);
  world.apple.calls.length = 0;
  const late = await island(world, id, "update", 3, 0);
  assert.deepEqual([late.status, late.body], [200, { delivered: "alert" }]);
  assert.equal(world.apple.calls[0]?.path, `/3/device/${DEVICE_TOKEN}`);
});

test("without a start token, start alerts the device token with a badge of the idea count", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: true });

  const result = await island(world, id, "start", 5, 2);
  assert.deepEqual([result.status, result.body], [200, { delivered: "alert" }]);
  assert.equal(world.apple.calls.length, 1);
  const [alert] = world.apple.calls;
  assert.equal(alert?.method, "POST");
  assert.equal(alert?.path, `/3/device/${DEVICE_TOKEN}`);
  assert.deepEqual(applePushHeaders(alert as AppleCall), {
    "apns-push-type": "alert",
    "apns-topic": BUNDLE,
    "apns-priority": "10",
    "apns-collapse-id": "waiting",
  });
  assert.deepEqual(alert?.body, { aps: { alert: DEVICE_ALERT, badge: 5 } });
  assert.equal((await world.store.getPairing(id))?.island.live, false);
});

test("with a start token but Live Activities disabled, every command goes to the device token", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: START_TOKEN, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });

  assert.deepEqual((await island(world, id, "start", 2, 0)).body, { delivered: "alert" });
  assert.deepEqual((await island(world, id, "update", 1, 0)).body, { delivered: "alert" });
  assert.deepEqual((await island(world, id, "end", 0, 0)).body, { delivered: "alert" });
  assert.deepEqual(
    world.apple.calls.map((call) => [call.path, call.body]),
    [
      [`/3/device/${DEVICE_TOKEN}`, { aps: { alert: DEVICE_ALERT, badge: 2 } }],
      [`/3/device/${DEVICE_TOKEN}`, { aps: { badge: 1 } }],
      [`/3/device/${DEVICE_TOKEN}`, { aps: { badge: 0 } }],
    ],
  );
});

test("with only a start token and Live Activities disabled, or no tokens at all, nothing is pushed and none is delivered", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const quiet = await paired(world, { startToken: START_TOKEN, deviceToken: null, activitiesEnabled: false });
  const bare = (await active(world)).id;
  for (const id of [quiet, bare]) {
    for (const command of ["start", "update", "end"]) {
      const result = await island(world, id, command, 2, 1);
      assert.deepEqual([result.status, result.body], [200, { delivered: "none" }], `${id} ${command}`);
    }
  }
  assert.equal(world.apple.calls.length, 0);
});

test("with a device token alone, an end that finds no activity clears the badge", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  assert.deepEqual((await island(world, id, "end", 0, 0)).body, { delivered: "alert" });
  assert.deepEqual(world.apple.calls[0]?.body, { aps: { badge: 0 } });
});

test("a push Apple refuses answers 200 with delivered none, is logged by status and reason, and is not remembered as sent", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  world.apple.respond = (call) =>
    call.path === CHANNELS ? { status: 201, headers: { "apns-channel-id": "Y2g" } } : { status: 429, body: { reason: "TooManyRequests" } };

  const result = await island(world, id, "start", 3, 1);
  assert.deepEqual([result.status, result.body], [200, { delivered: "none" }]);
  assert.deepEqual((await world.store.getPairing(id))?.island, { live: false, startedAt: 0, ideas: 0, signIns: 0, asleep: false, lastTimestamp: 0 });

  const logged = world.logs.filter((entry) => entry.event === "apns");
  assert.deepEqual(
    logged.map((entry) => entry.fields),
    [
      { route: "channel_create", status: 201, reason: null },
      { route: "start", status: 429, reason: "TooManyRequests" },
    ],
  );
  assert.ok(world.logs.some((entry) => entry.event === "island_push_failed" && entry.fields["status"] === 429));
});

test("a push Apple cannot be reached for answers 200 with delivered none", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  await world.apple.close();
  const result = await island(world, id, "start", 1, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "none" }]);
  assert.ok(world.logs.some((entry) => entry.event === "island_push_failed" && entry.fields["status"] === 0));
});

test("logs carry route names, statuses, reasons, and counts, and never a token, a key, or a channel id", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  world.apple.respond = (call) => (call.path === CHANNELS ? { status: 201, headers: { "apns-channel-id": "Y2hhbm5lbC01" } } : { status: 400, body: { reason: "PayloadTooLarge" } });
  await island(world, id, "start", 1, 0);
  await island(world, id, "update", 1, 0);

  const providerToken = decodeProviderToken(world, world.apple.calls[0]?.headers["authorization"]).token;
  const text = JSON.stringify(world.logs);
  for (const secret of [START_TOKEN, DEVICE_TOKEN, providerToken, "Y2hhbm5lbC01", "BEGIN PRIVATE KEY", "KEYID12345"]) {
    assert.ok(!text.includes(secret), secret);
  }
  assert.ok(text.includes("PayloadTooLarge"));
});

test("a start token Apple reports gone is forgotten, and the device token stays", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  world.apple.respond = (call) =>
    call.path === `/3/device/${START_TOKEN}` ? { status: 410, body: { reason: "Unregistered" } } : call.method === "POST" && call.path === CHANNELS ? { status: 201, headers: { "apns-channel-id": "Y2g" } } : { status: 200 };

  const result = await island(world, id, "start", 1, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "none" }]);
  const stored = await world.store.getPairing(id);
  assert.equal(stored?.startToken, null);
  assert.equal(stored?.deviceToken, DEVICE_TOKEN);
  assert.equal(stored?.island.live, false);

  // With the start token gone the next start falls back to the device token.
  world.apple.respond = () => ({ status: 200 });
  assert.deepEqual((await island(world, id, "start", 1, 0)).body, { delivered: "alert" });
});

test("a device token Apple rejects as BadDeviceToken or reports gone is forgotten; other 400s keep it", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });

  world.apple.respond = () => ({ status: 400, body: { reason: "PayloadEmpty" } });
  await island(world, id, "update", 1, 0);
  assert.equal((await world.store.getPairing(id))?.deviceToken, DEVICE_TOKEN);

  world.apple.respond = () => ({ status: 400, body: { reason: "BadDeviceToken" } });
  assert.deepEqual((await island(world, id, "update", 1, 0)).body, { delivered: "none" });
  assert.equal((await world.store.getPairing(id))?.deviceToken, null);

  await asPhone(world, { method: "PUT", path: `/v1/pairings/${id}/push`, body: { deviceToken: DEVICE_TOKEN, activitiesEnabled: false } });
  world.apple.respond = () => ({ status: 410 });
  await island(world, id, "update", 1, 0);
  assert.equal((await world.store.getPairing(id))?.deviceToken, null);
  assert.ok(world.logs.some((entry) => entry.event === "token_cleared" && entry.fields["token"] === "deviceToken"));
});

test("a failure on a channel push never clears a token", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 1, 0);
  world.apple.respond = () => ({ status: 410 });
  assert.deepEqual((await island(world, id, "update", 1, 0)).body, { delivered: "none" });
  const stored = await world.store.getPairing(id);
  assert.deepEqual([stored?.startToken, stored?.deviceToken], [START_TOKEN, DEVICE_TOKEN]);
});

test("a channel that cannot be created leaves the start undelivered and the next start tries again", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  world.apple.respond = () => ({ status: 503 });
  assert.deepEqual((await island(world, id, "start", 1, 0)).body, { delivered: "none" });
  assert.equal(world.apple.calls.length, 1);
  assert.equal((await world.store.getPairing(id))?.channelId, null);
  assert.deepEqual((await world.store.getPairing(id))?.island.live, false);

  world.apple.respond = (call) => (call.path === CHANNELS ? { status: 201, headers: { "apns-channel-id": "Y2g" } } : { status: 200 });
  assert.deepEqual((await island(world, id, "start", 1, 0)).body, { delivered: "activity" });
});

test("a channel creation answer without a usable channel id is a failure", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  world.apple.respond = () => ({ status: 201 });
  assert.deepEqual((await island(world, id, "start", 1, 0)).body, { delivered: "none" });
  assert.equal(world.apple.calls.length, 1);
  world.apple.respond = () => ({ status: 201, headers: { "apns-channel-id": "bad id with spaces" } });
  assert.deepEqual((await island(world, id, "start", 1, 0)).body, { delivered: "none" });
});

test("channel pushes go to the broadcast host and everything else to the push host", async (t) => {
  const world = await startWorld({ separateBroadcast: true });
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  await island(world, id, "update", 2, 1);
  await island(world, id, "end", 0, 0);

  assert.deepEqual(
    world.apple.calls.map((call) => call.path),
    [CHANNELS, `/3/device/${START_TOKEN}`, `/3/device/${DEVICE_TOKEN}`],
  );
  assert.deepEqual(
    world.broadcast?.calls.map((call) => call.path),
    [BROADCASTS, BROADCASTS],
  );
  assert.deepEqual(
    world.broadcast?.calls.map((call) => (call.body as { aps: { event: string } }).aps.event),
    ["update", "end"],
  );
});

test("the provider token is an ES256 JWT with the key id and team id, signed with the .p8 key", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 1, 0);

  const token = decodeProviderToken(world, world.apple.calls[0]?.headers["authorization"]);
  assert.deepEqual(token.header, { alg: "ES256", kid: "KEYID12345" });
  assert.deepEqual(token.claims, { iss: "TEAMID1234", iat: SECONDS });
  assert.equal(token.signatureValid, true);
  assert.equal(Buffer.from(token.token.split(".")[2] ?? "", "base64url").length, 64);
});

test("the provider token is reused for 50 minutes across requests and instances, then reissued", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  const tokens: string[] = [];
  const push = async (): Promise<void> => {
    await island(world, id, "update", 1, 0);
    tokens.push(decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]).token);
  };

  await push();
  world.advance(49 * MINUTE + 59_000);
  await push();
  assert.equal(tokens[1], tokens[0]);

  world.advance(1000);
  await push();
  assert.notEqual(tokens[2], tokens[0]);
  const reissued = decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]);
  assert.equal(reissued.claims["iat"], SECONDS + 50 * 60);
  assert.equal(reissued.signatureValid, true);

  world.advance(49 * MINUTE);
  await push();
  assert.equal(tokens[3], tokens[2]);
});

test("a token another instance already stored is used rather than a new one issued", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  await island(world, id, "update", 1, 0);
  const first = decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]).token;

  // A second client sharing the store, as a second Cloud Run instance would.
  const other = createApns(
    {
      keyPem: generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey.export({ format: "pem", type: "pkcs8" }).toString(),
      keyId: "OTHERKEY",
      teamId: "OTHERTEAM",
      bundleId: BUNDLE,
      pushBase: world.apple.origin,
      broadcastBase: world.apple.origin,
      manageBase: world.apple.origin,
    },
    { store: world.store, clock: () => world.clock.now, log: () => {} },
  );
  t.after(() => other.close());
  await other.badge(DEVICE_TOKEN, 1);
  assert.equal(decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]).token, first);
});

test("ExpiredProviderToken is answered with one fresh token and one retry", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  let refusals = 1;
  world.apple.respond = () => (refusals-- > 0 ? { status: 403, body: { reason: "ExpiredProviderToken" } } : { status: 200 });

  const result = await island(world, id, "update", 1, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "alert" }]);
  assert.equal(world.apple.calls.length, 2);
  const [first, second] = world.apple.calls.map((call) => decodeProviderToken(world, call.headers["authorization"]));
  assert.notEqual(second?.token, first?.token);
  assert.equal(second?.signatureValid, true);
  assert.deepEqual(world.apple.calls[0]?.body, world.apple.calls[1]?.body);

  // The fresh token is the one stored, so the next push reuses it.
  await island(world, id, "update", 2, 0);
  assert.equal(decodeProviderToken(world, world.apple.calls[2]?.headers["authorization"]).token, second?.token);
});

test("ExpiredProviderToken twice is not retried a second time", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  world.apple.respond = () => ({ status: 403, body: { reason: "ExpiredProviderToken" } });
  const result = await island(world, id, "update", 1, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "none" }]);
  assert.equal(world.apple.calls.length, 2);
});

test("island rejects a body that is not a command with counts from 0 to 999", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  const bad = [
    { command: "begin", ideas: 1, signIns: 0 },
    { command: "START", ideas: 1, signIns: 0 },
    { ideas: 1, signIns: 0 },
    { command: "update", ideas: -1, signIns: 0 },
    { command: "update", ideas: 1000, signIns: 0 },
    { command: "update", ideas: 1, signIns: 1000 },
    { command: "update", ideas: 1.5, signIns: 0 },
    { command: "update", ideas: "1", signIns: 0 },
    { command: "update", ideas: 1 },
    { command: "update", signIns: 0 },
    { command: "update", ideas: null, signIns: 0 },
  ];
  for (const body of bad) {
    const result = await asMac(world, { method: "POST", path: `/v1/pairings/${id}/island`, body });
    assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }], JSON.stringify(body));
  }
  assert.equal(world.apple.calls.length, 0);
  const edge = await island(world, id, "update", 999, 999);
  assert.equal(edge.status, 200);
  assert.deepEqual((await world.store.getPairing(id))?.island.ideas, 999);
});

test("the push registration leaves a stored token as it is when the token is null or left out, and always stores activitiesEnabled", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = (await active(world)).id;
  const path = `/v1/pairings/${id}/push`;
  const put = (body: unknown) => asPhone(world, { method: "PUT", path, body });
  const held = async () => {
    const stored = await world.store.getPairing(id);
    return [stored?.startToken, stored?.deviceToken, stored?.activitiesEnabled];
  };

  assert.equal((await put({ startToken: START_TOKEN.toUpperCase(), deviceToken: DEVICE_TOKEN, activitiesEnabled: true })).status, 204);
  assert.deepEqual(await held(), [START_TOKEN, DEVICE_TOKEN, true]);

  assert.equal((await put({ activitiesEnabled: false })).status, 204);
  assert.deepEqual(await held(), [START_TOKEN, DEVICE_TOKEN, false]);

  assert.equal((await put({ startToken: null, deviceToken: null, activitiesEnabled: true })).status, 204);
  assert.deepEqual(await held(), [START_TOKEN, DEVICE_TOKEN, true]);

  const newer = "ef".repeat(40);
  assert.equal((await put({ startToken: newer, activitiesEnabled: true })).status, 204);
  assert.deepEqual(await held(), [newer, DEVICE_TOKEN, true]);
  assert.equal((await put({ deviceToken: START_TOKEN, startToken: null, activitiesEnabled: false })).status, 204);
  assert.deepEqual(await held(), [newer, START_TOKEN, false]);
});

test("the push registration validates every field and stores nothing from a refused one", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = (await active(world)).id;
  const path = `/v1/pairings/${id}/push`;
  const put = (body: unknown) => asPhone(world, { method: "PUT", path, body });
  assert.equal((await put({ startToken: START_TOKEN, deviceToken: DEVICE_TOKEN, activitiesEnabled: true })).status, 204);

  for (const body of [
    {},
    { startToken: START_TOKEN },
    { activitiesEnabled: "yes" },
    { activitiesEnabled: 1 },
    { activitiesEnabled: null },
    { startToken: 7, activitiesEnabled: false },
    { startToken: "zz".repeat(32), activitiesEnabled: false },
    { startToken: "ab".repeat(15), activitiesEnabled: false },
    { startToken: "ab".repeat(101), activitiesEnabled: false },
    { startToken: `${"ab".repeat(31)}a`, activitiesEnabled: false },
    { deviceToken: `${DEVICE_TOKEN}\n`, activitiesEnabled: false },
    { deviceToken: "", activitiesEnabled: false },
    { deviceToken: DEVICE_TOKEN, startToken: "nope", activitiesEnabled: false },
  ]) {
    const result = await put(body);
    assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }], JSON.stringify(body));
  }
  const stored = await world.store.getPairing(id);
  assert.deepEqual([stored?.startToken, stored?.deviceToken, stored?.activitiesEnabled], [START_TOKEN, DEVICE_TOKEN, true]);
});

test("the island is refused with 409 conflict before the pairing is active and pushes nothing", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  const result = await island(world, pairing.id, "start", 1, 0);
  assert.deepEqual([result.status, result.body], [409, { error: "conflict" }]);
  assert.equal(world.apple.calls.length, 0);
});

test("each push to a pairing's channel is stamped above the one before, even within one second", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 1, 0);
  await island(world, id, "update", 2, 0);
  await island(world, id, "update", 3, 0);
  await island(world, id, "end", 0, 0);
  await island(world, id, "start", 1, 0);

  const stamps = world.apple.calls
    .filter((call) => /^\/(4\/broadcasts|3\/device\/ab)/.test(call.path))
    .map((call) => (call.body as { aps: { timestamp: number; event: string } }).aps);
  assert.deepEqual(
    stamps.map((aps) => [aps.event, aps.timestamp]),
    [
      ["start", SECONDS],
      ["update", SECONDS + 1],
      ["update", SECONDS + 2],
      ["end", SECONDS + 3],
      ["start", SECONDS + 4],
    ],
  );
  assert.equal((await world.store.getPairing(id))?.island.lastTimestamp, SECONDS + 4);

  world.advance(10_000);
  await island(world, id, "update", 5, 0);
  const latest = world.apple.to(BROADCASTS).at(-1)?.body as { aps: { timestamp: number } };
  assert.equal(latest.aps.timestamp, SECONDS + 10);
});

test("a channel end is dismissed at the time it is sent, whatever stamp it carries", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 1, 0);
  await island(world, id, "update", 1, 0);
  await island(world, id, "end", 0, 0);
  const end = world.apple.to(BROADCASTS).at(-1)?.body as { aps: Record<string, unknown> };
  assert.equal(end.aps["timestamp"], SECONDS + 2);
  assert.equal(end.aps["dismissal-date"], SECONDS);
});

test("a push Apple refuses does not advance the channel's timestamp", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 1, 0);
  world.apple.respond = () => ({ status: 500 });
  await island(world, id, "update", 2, 0);
  world.apple.respond = () => ({ status: 200 });
  await island(world, id, "update", 3, 0);
  const sent = world.apple.to(BROADCASTS).map((call) => (call.body as { aps: { timestamp: number } }).aps.timestamp);
  assert.deepEqual(sent, [SECONDS + 1, SECONDS + 1]);
});

test("update and end reach a live activity through its channel when the phone later sends a null start token", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  await registerPush(world, id, { startToken: null, deviceToken: null, activitiesEnabled: true });
  world.apple.calls.length = 0;

  assert.deepEqual((await island(world, id, "end", 0, 0)).body, { delivered: "activity" });
  assert.deepEqual(world.apple.calls.map((call) => call.path), [BROADCASTS, `/3/device/${DEVICE_TOKEN}`]);
  assert.equal((world.apple.calls[0]?.body as { aps: { event: string } }).aps.event, "end");
});

test("update and end reach a live activity through its channel when Live Activities are turned off", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  await registerPush(world, id, { activitiesEnabled: false });
  world.apple.calls.length = 0;

  assert.deepEqual((await island(world, id, "update", 2, 1)).body, { delivered: "activity" });
  assert.deepEqual((await island(world, id, "end", 0, 0)).body, { delivered: "activity" });
  assert.deepEqual(
    world.apple.calls.map((call) => [call.path, (call.body as { aps: { event?: string } }).aps.event]),
    [
      [BROADCASTS, "update"],
      [BROADCASTS, "end"],
      [`/3/device/${DEVICE_TOKEN}`, undefined],
    ],
  );
});

test("update and end reach a live activity through its channel after its start token is reported dead", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  await world.store.clearToken(id, "startToken");
  await world.store.clearToken(id, "deviceToken");
  world.apple.calls.length = 0;

  assert.deepEqual((await island(world, id, "update", 2, 1)).body, { delivered: "activity" });
  assert.deepEqual((await island(world, id, "end", 0, 0)).body, { delivered: "activity" });
  assert.deepEqual(world.apple.calls.map((call) => call.path), [BROADCASTS, BROADCASTS]);
  // With no start token a new start is a plain alert, and with no device token there is none.
  assert.deepEqual((await island(world, id, "start", 1, 0)).body, { delivered: "none" });
});

test("a start still needs a start token and Live Activities enabled", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  await island(world, id, "start", 3, 1);
  await registerPush(world, id, { activitiesEnabled: false });
  world.apple.calls.length = 0;
  assert.deepEqual((await island(world, id, "start", 4, 1)).body, { delivered: "alert" });
  assert.deepEqual(world.apple.calls.map((call) => call.path), [`/3/device/${DEVICE_TOKEN}`]);
  assert.deepEqual(world.apple.calls[0]?.body, { aps: { alert: DEVICE_ALERT, badge: 4 } });
});

test("a request Apple does not answer is given up after the timeout, and the next push opens a new connection", async (t) => {
  const world = await startWorld({ appleTimeoutMs: 300 });
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  world.apple.respond = () => "never";

  const timed = async (): Promise<number> => {
    const started = Date.now();
    const result = await island(world, id, "update", 1, 0);
    assert.deepEqual([result.status, result.body], [200, { delivered: "none" }]);
    return Date.now() - started;
  };
  const first = await timed();
  const second = await timed();
  for (const elapsed of [first, second]) {
    assert.ok(elapsed >= 250 && elapsed < 2000, `a push took ${elapsed} ms against a 300 ms timeout`);
  }
  assert.equal(world.apple.calls.length, 2);
  assert.equal(world.apple.sessionCount, 2, "the second push reused the connection that did not answer");
  const failures = world.logs.filter((entry) => entry.event === "apns");
  assert.deepEqual(failures.map((entry) => [entry.fields["status"], entry.fields["reason"]]), [
    [0, "timeout"],
    [0, "timeout"],
  ]);

  world.apple.respond = () => ({ status: 200 });
  assert.deepEqual((await island(world, id, "update", 2, 0)).body, { delivered: "alert" });
  assert.equal(world.apple.sessionCount, 3);
});

test("a connection that carries answers is reused", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  for (let count = 1; count <= 3; count += 1) {
    assert.deepEqual((await island(world, id, "update", count, 0)).body, { delivered: "alert" });
  }
  assert.equal(world.apple.calls.length, 3);
  assert.equal(world.apple.sessionCount, 1);
});

test("a request to Apple waits 5 seconds for an answer", () => {
  assert.equal(REQUEST_TIMEOUT_MS, 5000);
});

test("the provider token is held in memory, and the store is asked again only after 40 minutes", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  let asked = 0;
  const original = world.store.providerToken.bind(world.store);
  world.store.providerToken = (request) => {
    asked += 1;
    return original(request);
  };
  const tokens: string[] = [];
  const push = async (): Promise<void> => {
    await island(world, id, "update", 1, 0);
    tokens.push(decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]).token);
  };

  await push();
  assert.equal(asked, 1);
  world.advance(10 * MINUTE);
  await push();
  world.advance(29 * MINUTE + 59_000);
  await push();
  assert.equal(asked, 1, "a token under 40 minutes old came from memory");
  assert.deepEqual([tokens[1], tokens[2]], [tokens[0], tokens[0]]);

  world.advance(1000);
  await push();
  assert.equal(asked, 2, "at 40 minutes the store is consulted");
  assert.equal(tokens[3], tokens[0], "and still holds the token, which is under 50 minutes old");
  world.advance(9 * MINUTE);
  await push();
  assert.equal(asked, 3);
  assert.equal(tokens[4], tokens[0]);

  world.advance(MINUTE);
  await push();
  assert.equal(asked, 4);
  assert.notEqual(tokens[5], tokens[0], "at 50 minutes a new token is issued");
  world.advance(30 * MINUTE);
  await push();
  assert.equal(asked, 4, "and that one is held in memory in turn");
  assert.equal(tokens[6], tokens[5]);
});

test("a provider token Apple refused is replaced through the store even while memory holds it", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: false });
  const requests: { replacing: string | undefined }[] = [];
  const original = world.store.providerToken.bind(world.store);
  world.store.providerToken = (request) => {
    requests.push({ replacing: request.replacing });
    return original(request);
  };
  await island(world, id, "update", 1, 0);
  const first = decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]).token;
  assert.deepEqual(requests, [{ replacing: undefined }]);

  let refusals = 1;
  world.apple.respond = () => (refusals-- > 0 ? { status: 403, body: { reason: "ExpiredProviderToken" } } : { status: 200 });
  assert.deepEqual((await island(world, id, "update", 2, 0)).body, { delivered: "alert" });
  assert.deepEqual(requests, [{ replacing: undefined }, { replacing: first }]);
  const retried = decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]).token;
  assert.notEqual(retried, first);

  await island(world, id, "update", 3, 0);
  assert.equal(requests.length, 2);
  assert.equal(decodeProviderToken(world, world.apple.calls.at(-1)?.headers["authorization"]).token, retried);
});

test("a channel created for a pairing that was deleted meanwhile is released at Apple", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  const original = world.store.setChannel.bind(world.store);
  world.store.setChannel = async (pairing, channel) => {
    await world.store.deletePairing(pairing);
    return original(pairing, channel);
  };

  const result = await island(world, id, "start", 1, 0);
  assert.deepEqual([result.status, result.body], [200, { delivered: "none" }]);
  assert.deepEqual(world.apple.calls.map((call) => [call.method, call.path]), [
    ["POST", CHANNELS],
    ["DELETE", CHANNELS],
  ]);
  assert.equal(world.apple.calls[1]?.headers["apns-channel-id"], "Y2hhbm5lbC01");
});

test("a channel created while another start stored its own is released, and the stored one is used", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const id = await paired(world, withActivities);
  const original = world.store.setChannel.bind(world.store);
  world.store.setChannel = async (pairing) => original(pairing, "b3RoZXJDaGFubmVs");

  assert.deepEqual((await island(world, id, "start", 1, 0)).body, { delivered: "activity" });
  assert.deepEqual(world.apple.calls.map((call) => [call.method, call.path]), [
    ["POST", CHANNELS],
    ["DELETE", CHANNELS],
    ["POST", `/3/device/${START_TOKEN}`],
  ]);
  assert.equal(world.apple.calls[1]?.headers["apns-channel-id"], "Y2hhbm5lbC01");
  assert.equal((world.apple.calls[2]?.body as { aps: Record<string, unknown> }).aps["input-push-channel"], "b3RoZXJDaGFubmVs");
});

test("a request that outlives its pairing between the lookup and the nonce is refused with 401", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const original = world.store.getPairing.bind(world.store);
  world.store.getPairing = async (id) => {
    const found = await original(id);
    await world.store.deletePairing(id);
    return found;
  };
  const result = await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/decisions` });
  assert.deepEqual([result.status, result.body], [401, { error: "unauthorized" }]);
  assert.equal(world.store.footprint(pairing.id).nonces, 0);
});
