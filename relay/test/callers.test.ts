import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import test from "node:test";
import { createApp } from "../src/app.js";
import { MemoryStore } from "../src/store.js";
import {
  ADMIN_TOKEN,
  DEVICE_TOKEN,
  TICK_TOKEN,
  active,
  asMac,
  asPhone,
  b64,
  call,
  enrolled,
  makeIdentity,
  offer,
  startWorld,
  welcome,
  type CallOptions,
  type Role,
  type World,
} from "./helpers.js";

const UNAUTHORIZED = { error: "unauthorized" };
const CLOCK_SKEW = { error: "clock_skew" };
const DECISION = "6f1d7c1e-3a52-4f0e-9a4d-0a1b2c3d4e5f";

type Prep = "enrolled" | "welcomed" | "active" | "snapshot";

interface Row {
  method: string;
  path: (id: string) => string;
  caller: "mac" | "phone" | "either";
  /** The pairing's state before the request, chosen so the request succeeds. */
  prep: Prep;
  body?: unknown;
  expect: number;
  /** The request deletes the pairing, so a repeat of it fails for a reason other than its nonce. */
  destroys?: boolean;
}

const rows: Row[] = [
  { method: "GET", path: (id) => `/v1/pairings/${id}/hello`, caller: "mac", prep: "enrolled", expect: 200 },
  {
    method: "PUT",
    path: (id) => `/v1/pairings/${id}/welcome`,
    caller: "mac",
    prep: "enrolled",
    body: { welcome: b64("sealed") },
    expect: 204,
  },
  { method: "GET", path: (id) => `/v1/pairings/${id}/welcome`, caller: "phone", prep: "welcomed", expect: 200 },
  { method: "POST", path: (id) => `/v1/pairings/${id}/confirm`, caller: "mac", prep: "welcomed", expect: 204 },
  { method: "DELETE", path: (id) => `/v1/pairings/${id}`, caller: "either", prep: "active", expect: 204, destroys: true },
  {
    method: "PUT",
    path: (id) => `/v1/pairings/${id}/snapshot`,
    caller: "mac",
    prep: "active",
    body: { revision: 1, frame: b64("frame") },
    expect: 200,
  },
  { method: "GET", path: (id) => `/v1/pairings/${id}/snapshot`, caller: "phone", prep: "snapshot", expect: 200 },
  {
    method: "POST",
    path: (id) => `/v1/pairings/${id}/decisions`,
    caller: "phone",
    prep: "active",
    body: { id: DECISION, frame: b64("decision") },
    expect: 204,
  },
  { method: "GET", path: (id) => `/v1/pairings/${id}/decisions`, caller: "mac", prep: "active", expect: 200 },
  {
    method: "DELETE",
    path: (id) => `/v1/pairings/${id}/decisions/${DECISION}`,
    caller: "mac",
    prep: "active",
    expect: 204,
  },
  {
    method: "PUT",
    path: (id) => `/v1/pairings/${id}/push`,
    caller: "phone",
    prep: "active",
    body: { startToken: null, deviceToken: DEVICE_TOKEN, activitiesEnabled: true },
    expect: 204,
  },
  {
    method: "POST",
    path: (id) => `/v1/pairings/${id}/island`,
    caller: "mac",
    prep: "active",
    body: { command: "update", ideas: 1, signIns: 0 },
    expect: 200,
  },
];

async function prepare(world: World, prep: Prep): Promise<string> {
  switch (prep) {
    case "enrolled":
      return (await enrolled(world)).id;
    case "welcomed": {
      const pairing = await enrolled(world);
      assert.equal((await welcome(world, pairing.id)).status, 204);
      return pairing.id;
    }
    case "active":
      return (await active(world)).id;
    case "snapshot": {
      const pairing = await active(world);
      const stored = await asMac(world, {
        method: "PUT",
        path: `/v1/pairings/${pairing.id}/snapshot`,
        body: { revision: 1, frame: b64("frame") },
      });
      assert.equal(stored.status, 200);
      return pairing.id;
    }
  }
}

async function withRow(
  row: Row,
  run: (
    world: World,
    id: string,
    send: (role: Role, overrides?: Partial<CallOptions>) => ReturnType<typeof call>,
  ) => Promise<void>,
): Promise<void> {
  const world = await startWorld();
  try {
    const id = await prepare(world, row.prep);
    await run(world, id, (role, overrides = {}) =>
      call(world, {
        method: row.method,
        path: row.path(id),
        body: row.body,
        as: { role, identity: role === "mac" ? world.mac : world.phone },
        ...overrides,
      }),
    );
  } finally {
    await world.close();
  }
}

for (const row of rows) {
  const label = `${row.method} ${row.path("{id}").replace(DECISION, "{decision}")}`;
  const allowed: Role[] = row.caller === "either" ? ["mac", "phone"] : [row.caller];
  const refused: Role | null = row.caller === "either" ? null : row.caller === "mac" ? "phone" : "mac";

  for (const role of allowed) {
    test(`${label}: a request signed by the ${role} succeeds with ${row.expect}`, () =>
      withRow(row, async (_world, _id, send) => {
        assert.equal((await send(role)).status, row.expect);
      }));
  }

  if (refused !== null) {
    test(`${label}: a request signed by the ${refused} is 401 unauthorized`, () =>
      withRow(row, async (_world, _id, send) => {
        const result = await send(refused);
        assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
      }));

    test(`${label}: the ${refused}'s key claiming the ${row.caller} role is 401 unauthorized`, () =>
      withRow(row, async (world, id) => {
        const claimed = row.caller === "mac" ? world.phone : world.mac;
        const result = await call(world, {
          method: row.method,
          path: row.path(id),
          body: row.body,
          as: { role: row.caller === "either" ? "mac" : row.caller, identity: claimed },
        });
        assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
      }));
  }

  test(`${label}: an unsigned request is 401 unauthorized`, () =>
    withRow(row, async (world, id) => {
      const result = await call(world, { method: row.method, path: row.path(id), body: row.body });
      assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
    }));

  test(`${label}: a bearer token in place of a signature is 401 unauthorized`, () =>
    withRow(row, async (world, id) => {
      for (const bearer of [ADMIN_TOKEN, TICK_TOKEN]) {
        const result = await call(world, { method: row.method, path: row.path(id), body: row.body, bearer });
        assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
      }
    }));

  test(`${label}: a signature by a key the pairing does not hold is 401 unauthorized`, () =>
    withRow(row, async (world, id) => {
      const result = await call(world, {
        method: row.method,
        path: row.path(id),
        body: row.body,
        as: { role: allowed[0] ?? "mac", identity: makeIdentity() },
      });
      assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
    }));

  test(`${label}: a pairing that does not exist is 401 unauthorized, not 404`, () =>
    withRow(row, async (world) => {
      const result = await call(world, {
        method: row.method,
        path: row.path(randomBytes(16).toString("base64url")),
        body: row.body,
        as: { role: allowed[0] ?? "mac", identity: allowed[0] === "phone" ? world.phone : world.mac },
      });
      assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
    }));

  test(`${label}: a corrupted signature is 401 unauthorized`, () =>
    withRow(row, async (_world, _id, send) => {
      const result = await send(allowed[0] ?? "mac", { corrupt: true });
      assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
    }));

  test(`${label}: a signature over a different path is 401 unauthorized`, () =>
    withRow(row, async (_world, id, send) => {
      const result = await send(allowed[0] ?? "mac", { signedPath: `${row.path(id)}?x=1` });
      assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
    }));

  test(`${label}: a role header that disagrees with the signed role is 401 unauthorized`, () =>
    withRow(row, async (_world, _id, send) => {
      const role = allowed[0] ?? "mac";
      const result = await send(role, { roleHeader: role === "mac" ? "phone" : "mac" });
      assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED]);
    }));

  test(`${label}: a role header that is neither mac nor phone is 401 unauthorized`, () =>
    withRow(row, async (_world, _id, send) => {
      for (const roleHeader of ["admin", "MAC", ""]) {
        const result = await send(allowed[0] ?? "mac", { roleHeader });
        assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED], roleHeader);
      }
    }));

  test(`${label}: a nonce that fails the pattern is 401 unauthorized`, () =>
    withRow(row, async (_world, _id, send) => {
      for (const nonce of ["short", "a".repeat(65), "has space in nonce!!", "a".repeat(15)]) {
        const result = await send(allowed[0] ?? "mac", { nonce });
        assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED], nonce);
      }
    }));

  test(`${label}: a request 301 seconds from the relay's clock is 401 clock_skew, and 300 seconds is accepted`, () =>
    withRow(row, async (world, _id, send) => {
      const role = allowed[0] ?? "mac";
      const now = Math.floor(world.clock.now / 1000);
      for (const time of [now - 301, now + 301, now - 3600, now + 3600]) {
        const result = await send(role, { time });
        assert.deepEqual([result.status, result.body], [401, CLOCK_SKEW], String(time - now));
      }
      assert.equal((await send(role, { time: now + 300 })).status, row.expect);
    }));

  test(`${label}: a time outside the window is clock_skew whatever else is wrong, and for a pairing that does not exist`, () =>
    withRow(row, async (world, id, send) => {
      const role = allowed[0] ?? "mac";
      const skewed = Math.floor(world.clock.now / 1000) - 1000;
      const unknown = row.path(randomBytes(16).toString("base64url"));
      const attempts: Partial<CallOptions>[] = [
        { time: skewed },
        { time: skewed, corrupt: true },
        { time: skewed, nonce: "short" },
        { time: skewed, roleHeader: "admin" },
        { time: skewed, signedPath: `${row.path(id)}?x=1` },
        { time: skewed, path: unknown },
      ];
      for (const attempt of attempts) {
        const result = await send(role, attempt);
        assert.deepEqual([result.status, result.body], [401, CLOCK_SKEW], JSON.stringify(attempt));
      }
      const strangeRole = await call(world, {
        method: row.method,
        path: row.path(id),
        body: row.body,
        as: { role, identity: role === "mac" ? world.mac : world.phone },
        time: skewed,
        roleHeader: "phone-or-mac",
      });
      assert.deepEqual([strangeRole.status, strangeRole.body], [401, CLOCK_SKEW]);
    }));

  test(`${label}: a missing or malformed time is 401 unauthorized, not clock_skew`, () =>
    withRow(row, async (world, id) => {
      const path = row.path(id);
      const bare = await call(world, { method: row.method, path, body: row.body });
      assert.deepEqual([bare.status, bare.body], [401, UNAUTHORIZED]);
      for (const time of ["", "abc", "-5", "1e3", "05", "+5"]) {
        const result = await call(world, {
          method: row.method,
          path,
          body: row.body,
          headers: { "x-sv-role": allowed[0] ?? "mac", "x-sv-time": time, "x-sv-nonce": randomBytes(16).toString("base64url"), "x-sv-signature": b64(Buffer.alloc(64)) },
        });
        assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED], JSON.stringify(time));
      }
    }));

  test(`${label}: a request whose time is 300 seconds in the past is accepted`, () =>
    withRow(row, async (world, _id, send) => {
      const now = Math.floor(world.clock.now / 1000);
      assert.equal((await send(allowed[0] ?? "mac", { time: now - 300 })).status, row.expect);
    }));

  if (!row.destroys) {
    test(`${label}: repeating a request with the same nonce is 401 unauthorized`, () =>
      withRow(row, async (_world, _id, send) => {
        const role = allowed[0] ?? "mac";
        const nonce = randomBytes(16).toString("base64url");
        assert.equal((await send(role, { nonce })).status, row.expect);
        const replay = await send(role, { nonce });
        assert.deepEqual([replay.status, replay.body], [401, UNAUTHORIZED]);
      }));
  }
}

test("a nonce is remembered per role, so the Mac and the phone may each use the same one", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const nonce = randomBytes(16).toString("base64url");
  const mac = await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/decisions`, nonce });
  const phone = await asPhone(world, { method: "GET", path: `/v1/pairings/${pairing.id}/snapshot`, nonce });
  assert.equal(mac.status, 200);
  assert.equal(phone.status, 404);
});

test("a nonce is not spent by a request whose signature fails", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/decisions`;
  const nonce = randomBytes(16).toString("base64url");
  assert.equal((await asMac(world, { method: "GET", path, nonce, corrupt: true })).status, 401);
  assert.equal((await asMac(world, { method: "GET", path, nonce })).status, 200);
});

test("a nonce is refused for 11 minutes and accepted again after", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/decisions`;
  const nonce = randomBytes(16).toString("base64url");
  assert.equal((await asMac(world, { method: "GET", path, nonce })).status, 200);
  // Each repeat is freshly signed with a current time, so only the nonce can refuse it.
  world.advance(10 * 60 * 1000 + 59_000);
  assert.equal((await asMac(world, { method: "GET", path, nonce })).status, 401);
  world.advance(1000);
  assert.equal((await asMac(world, { method: "GET", path, nonce })).status, 200);
});

test("the very same signed bytes are refused when replayed at the far edge of their time window", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/decisions`;
  const signedAt = Math.floor(world.clock.now / 1000);
  const nonce = randomBytes(16).toString("base64url");
  const request = { method: "GET", path, nonce, time: signedAt };

  // The relay accepts a request signed at `signedAt` from 300 seconds before it to 300 seconds
  // after: 10 minutes apart, a gap a remembered nonce has to outlast.
  world.clock.now = (signedAt - 300) * 1000;
  assert.equal((await asMac(world, request)).status, 200);
  world.clock.now = (signedAt + 300) * 1000;
  const replay = await asMac(world, request);
  assert.deepEqual([replay.status, replay.body], [401, UNAUTHORIZED]);
  world.clock.now = (signedAt + 301) * 1000;
  assert.deepEqual((await asMac(world, request)).body, CLOCK_SKEW);
});

// The callers that carry a bearer token

test("POST /v1/pairings needs the admin token", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const body = {
    pairing: randomBytes(16).toString("base64url"),
    macSigning: b64(world.mac.publicKey),
    enrollmentHash: createHash("sha256").update("x").digest("hex"),
    expires: Math.floor(world.clock.now / 1000) + 300,
  };
  for (const bearer of [undefined, "", "wrong-admin-token-000001", TICK_TOKEN, ADMIN_TOKEN.slice(0, -1), `${ADMIN_TOKEN}x`]) {
    const result = await call(world, { method: "POST", path: "/v1/pairings", body, ...(bearer === undefined ? {} : { bearer }) });
    assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED], String(bearer));
  }
  const signed = await asMac(world, { method: "POST", path: "/v1/pairings", body });
  assert.equal(signed.status, 401);
  assert.equal((await world.store.listPending()).length, 0);
  assert.equal((await call(world, { method: "POST", path: "/v1/pairings", body, bearer: ADMIN_TOKEN })).status, 201);
});

test("POST /v1/pairings/{id}/enroll needs that pairing's enrollment token", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const first = await offer(world);
  const second = await offer(world);
  const body = { phoneSigning: b64(world.phone.publicKey), hello: b64("hello") };
  const path = `/v1/pairings/${first.id}/enroll`;
  const wrong = [
    undefined,
    ADMIN_TOKEN,
    TICK_TOKEN,
    second.token,
    randomBytes(32).toString("base64url"),
    first.token.slice(0, -1),
    "not base64url!",
  ];
  for (const bearer of wrong) {
    const result = await call(world, { method: "POST", path, body, ...(bearer === undefined ? {} : { bearer }) });
    assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED], String(bearer));
  }
  const signed = await asMac(world, { method: "POST", path, body });
  assert.equal(signed.status, 401);
  const unknown = await call(world, {
    method: "POST",
    path: `/v1/pairings/${randomBytes(16).toString("base64url")}/enroll`,
    body,
    bearer: first.token,
  });
  assert.deepEqual([unknown.status, unknown.body], [401, UNAUTHORIZED]);
  assert.equal((await call(world, { method: "POST", path, body, bearer: first.token })).status, 204);
});

test("POST /v1/tick needs the tick token", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  for (const bearer of [undefined, ADMIN_TOKEN, "wrong-tick-token-0000001", `${TICK_TOKEN}x`]) {
    const result = await call(world, { method: "POST", path: "/v1/tick", ...(bearer === undefined ? {} : { bearer }) });
    assert.deepEqual([result.status, result.body], [401, UNAUTHORIZED], String(bearer));
  }
  const signed = await asMac(world, { method: "POST", path: "/v1/tick" });
  assert.equal(signed.status, 401);
  const result = await call(world, { method: "POST", path: "/v1/tick", bearer: TICK_TOKEN });
  assert.deepEqual([result.status, result.body], [204, null]);
});

test("GET /health answers anyone", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const result = await call(world, { method: "GET", path: "/health" });
  assert.equal(result.status, 200);
  assert.equal((await call(world, { method: "GET", path: "/healthz" })).status, 404);
});

test("the relay refuses to start with a short bearer secret", () => {
  const parts = { store: new MemoryStore(), apns: {} as never, clock: () => 0, log: () => {} };
  assert.throws(() => createApp({ ...parts, adminToken: "short", tickToken: TICK_TOKEN }));
  assert.throws(() => createApp({ ...parts, adminToken: ADMIN_TOKEN, tickToken: "" }));
});
