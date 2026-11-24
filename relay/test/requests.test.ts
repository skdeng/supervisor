import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { connect } from "node:net";
import test from "node:test";
import { createRelayServer, INBOUND_REQUEST_TIMEOUT_MS } from "../src/serve.js";
import {
  ADMIN_TOKEN,
  TICK_TOKEN,
  active,
  asMac,
  asPhone,
  b64,
  call,
  enrolled,
  offer,
  startWorld,
  type World,
} from "./helpers.js";

const NOT_FOUND = { error: "not_found" };
const TOO_LARGE = { error: "too_large" };

/** A JSON object padded with trailing spaces to an exact byte length. */
function paddedJson(value: unknown, length: number): Buffer {
  const text = JSON.stringify(value);
  assert.ok(text.length <= length);
  return Buffer.from(text + " ".repeat(length - text.length), "utf8");
}

test("an unknown path is 404 not_found", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  for (const path of [
    "/",
    "/v1",
    "/v2/pairings",
    "/v1/pairings/",
    "/v1/tick/",
    "/health/",
    "/v1/pairings/short/hello",
    `/v1/pairings/${pairing.id}/nope`,
    `/v1/pairings/${pairing.id}/hello/extra`,
    `/v1/pairings/${pairing.id}/decisions/not-a-uuid`,
    `/v1/pairings/${pairing.id}/decisions/${randomUUID()}/more`,
    `/v1/pairings/${"a".repeat(65)}`,
    `/v1/pairings/${pairing.id}%2Fhello`,
  ]) {
    const result = await asMac(world, { method: "GET", path });
    assert.deepEqual([result.status, result.body], [404, NOT_FOUND], path);
  }
});

test("the wrong method on a known route is 404 not_found, even with valid credentials", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const base = `/v1/pairings/${pairing.id}`;
  const attempts = [
    { method: "POST", path: "/health" },
    { method: "GET", path: "/v1/pairings" },
    { method: "GET", path: "/v1/tick" },
    { method: "PUT", path: `${base}/hello` },
    { method: "POST", path: `${base}/hello` },
    { method: "GET", path: `${base}/confirm` },
    { method: "GET", path: `${base}/enroll` },
    { method: "PATCH", path: `${base}/snapshot` },
    { method: "DELETE", path: `${base}/snapshot` },
    { method: "POST", path: `${base}/snapshot` },
    { method: "PUT", path: `${base}/decisions` },
    { method: "GET", path: `${base}/island` },
    { method: "PUT", path: `${base}/island` },
    { method: "POST", path: `${base}/push` },
    { method: "POST", path: `${base}/welcome` },
    { method: "GET", path: `${base}/decisions/${randomUUID()}` },
    { method: "OPTIONS", path: base },
    { method: "PUT", path: base },
  ];
  for (const attempt of attempts) {
    const bearer = attempt.path === "/v1/tick" ? TICK_TOKEN : ADMIN_TOKEN;
    const result = await call(world, {
      ...attempt,
      bearer,
      as: { role: "mac", identity: world.mac },
    });
    assert.deepEqual([result.status, result.body], [404, NOT_FOUND], `${attempt.method} ${attempt.path}`);
  }
});

test("a body that is not JSON, or not an object, is 400 bad_request on every route that reads one", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const base = `/v1/pairings/${pairing.id}`;
  for (const text of ["", "{", "[]", "null", "true", "7", '"x"', "{} {}", "\u0000"]) {
    for (const [send, method, path] of [
      [asMac, "PUT", `${base}/snapshot`],
      [asMac, "POST", `${base}/island`],
      [asPhone, "POST", `${base}/decisions`],
      [asPhone, "PUT", `${base}/push`],
    ] as const) {
      const result = await send(world, { method, path, body: text });
      assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }], `${method} ${path}: ${JSON.stringify(text)}`);
    }
  }
});

test("a body that is not valid UTF-8 is 400 bad_request", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const result = await asMac(world, {
    method: "POST",
    path: `/v1/pairings/${pairing.id}/island`,
    body: Buffer.from([0x7b, 0x22, 0xff, 0xfe, 0x22, 0x3a, 0x31, 0x7d]),
  });
  assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }]);
});

test("an error never repeats anything the request carried", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const marker = "MARKER-d41d8cd98f00b204e980";
  const results = await Promise.all([
    call(world, { method: "POST", path: "/v1/pairings", bearer: ADMIN_TOKEN, body: { pairing: marker, macSigning: marker, enrollmentHash: marker, expires: marker } }),
    call(world, { method: "POST", path: "/v1/pairings", bearer: marker, body: { pairing: marker } }),
    call(world, { method: "GET", path: `/v1/pairings/${marker}-${"x".repeat(20)}/hello` }),
    asMac(world, { method: "POST", path: `/v1/pairings/${pairing.id}/island`, body: { command: marker, ideas: marker, signIns: marker } }),
    asPhone(world, { method: "POST", path: `/v1/pairings/${pairing.id}/decisions`, body: { id: marker, frame: marker } }),
    call(world, { method: "GET", path: `/${marker}` }),
  ]);
  for (const result of results) {
    assert.ok(!result.text.includes("MARKER"), result.text);
    assert.match(result.text, /^\{"error":"[a-z_]+"\}$/);
  }
  assert.deepEqual(results.map((result) => result.status), [400, 401, 401, 400, 400, 404]);
});

test("a body over the 16 KiB limit is 413 too_large on the small routes, with or without credentials", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const base = `/v1/pairings/${pairing.id}`;
  const over = Buffer.alloc(16 * 1024 + 1, 0x20);

  for (const attempt of [
    { method: "POST", path: "/v1/pairings", bearer: ADMIN_TOKEN },
    { method: "POST", path: "/v1/pairings" },
    { method: "POST", path: "/v1/tick", bearer: TICK_TOKEN },
    { method: "POST", path: `${base}/enroll`, bearer: "anything" },
  ]) {
    const result = await call(world, { ...attempt, body: over });
    assert.deepEqual([result.status, result.body], [413, TOO_LARGE], `${attempt.method} ${attempt.path}`);
  }
  for (const [send, method, path] of [
    [asMac, "PUT", `${base}/welcome`],
    [asMac, "POST", `${base}/island`],
    [asMac, "GET", `${base}/decisions`],
    [asMac, "POST", `${base}/confirm`],
    [asPhone, "POST", `${base}/decisions`],
    [asPhone, "PUT", `${base}/push`],
    [asPhone, "GET", `${base}/snapshot`],
    [asPhone, "DELETE", base],
  ] as const) {
    const result = await send(world, { method, path, body: over });
    assert.deepEqual([result.status, result.body], [413, TOO_LARGE], `${method} ${path}`);
  }
  // Refused before anything was read, so the pairing is untouched.
  assert.equal(world.store.footprint(pairing.id).pairing, true);
});

test("a body of exactly 16 KiB is read, and one byte more is not", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/island`;
  const exact = await asMac(world, { method: "POST", path, body: paddedJson({ command: "update", ideas: 1, signIns: 1 }, 16 * 1024) });
  assert.equal(exact.status, 200);
  const over = await asMac(world, { method: "POST", path, body: paddedJson({ command: "update", ideas: 1, signIns: 1 }, 16 * 1024 + 1) });
  assert.deepEqual([over.status, over.body], [413, TOO_LARGE]);
});

test("the snapshot route reads up to 1 MiB and answers 413 too_large for one byte more", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/snapshot`;
  const body = { revision: 1, frame: b64(Buffer.alloc(716_800, 5)) };

  const exact = await asMac(world, { method: "PUT", path, body: paddedJson(body, 1024 * 1024) });
  assert.deepEqual([exact.status, exact.body], [200, { stored: true, revision: 1, phoneSeenAt: null }]);
  const over = await asMac(world, { method: "PUT", path, body: paddedJson({ ...body, revision: 2 }, 1024 * 1024 + 1) });
  assert.deepEqual([over.status, over.body], [413, TOO_LARGE]);
  assert.equal((await world.store.getSnapshot(pairing.id))?.revision, 1);
});

test("a body far over the limit is refused without being stored and the relay keeps serving", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const result = await asMac(world, {
    method: "PUT",
    path: `/v1/pairings/${pairing.id}/snapshot`,
    body: Buffer.alloc(3 * 1024 * 1024, 0x20),
    chunked: true,
  });
  assert.deepEqual([result.status, result.body], [413, TOO_LARGE]);
  assert.equal((await call(world, { method: "GET", path: "/health" })).status, 200);
});

test("a signature covers the path as sent, query included", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  const path = `/v1/pairings/${pairing.id}/hello`;

  assert.equal((await asMac(world, { method: "GET", path: `${path}?x=1` })).status, 200);
  assert.equal((await asMac(world, { method: "GET", path: `${path}?x=1`, signedPath: path })).status, 401);
  assert.equal((await asMac(world, { method: "GET", path, signedPath: `${path}?x=1` })).status, 401);
  assert.equal((await asMac(world, { method: "GET", path: `${path}?x=2`, signedPath: `${path}?x=1` })).status, 401);
});

test("a signature covers the body bytes as sent, not the JSON they parse to", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/island`;
  const compact = Buffer.from('{"command":"update","ideas":1,"signIns":0}');
  const spaced = Buffer.from('{ "command": "update", "ideas": 1, "signIns": 0 }');
  const changed = Buffer.from('{"command":"update","ideas":9,"signIns":0}');

  assert.equal((await asMac(world, { method: "POST", path, body: spaced, signedBody: compact })).status, 401);
  assert.equal((await asMac(world, { method: "POST", path, body: changed, signedBody: compact })).status, 401);
  assert.equal((await asMac(world, { method: "POST", path, body: compact })).status, 200);
  assert.equal((await asMac(world, { method: "POST", path, body: spaced })).status, 200);
});

test("a signed GET carries its empty body in the signature", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await enrolled(world);
  const path = `/v1/pairings/${pairing.id}/hello`;
  assert.equal((await asMac(world, { method: "GET", path, signedBody: Buffer.from("x") })).status, 401);
  assert.equal((await asMac(world, { method: "GET", path })).status, 200);
});

test("a route's pairing is the one in the signed path, so a signature for one pairing opens no other", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const first = await enrolled(world);
  const second = await enrolled(world);
  const result = await asMac(world, {
    method: "GET",
    path: `/v1/pairings/${second.id}/hello`,
    signedPath: `/v1/pairings/${first.id}/hello`,
  });
  assert.equal(result.status, 401);
});

test("an unexpected storage failure answers 503 unavailable and logs only the error's name", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const failing = Object.assign(new Error("secret detail the response must not carry"), { name: "StoreFailure" });
  world.store.listDecisions = () => Promise.reject(failing);
  const result = await asMac(world, { method: "GET", path: `/v1/pairings/${pairing.id}/decisions` });
  assert.deepEqual([result.status, result.body], [503, { error: "unavailable" }]);
  assert.ok(world.logs.some((entry) => entry.event === "request_failed" && entry.fields["error"] === "StoreFailure"));
  assert.ok(!JSON.stringify(world.logs).includes("secret detail"));
});

test("random garbage in a signed route's headers never reaches the store as a pairing lookup", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  let reads = 0;
  const original = world.store.getPairing.bind(world.store);
  world.store.getPairing = (id) => {
    reads += 1;
    return original(id);
  };
  const path = `/v1/pairings/${pairing.id}/decisions`;
  await asMac(world, { method: "GET", path, nonce: "short" });
  await asMac(world, { method: "GET", path, roleHeader: "root" });
  await asMac(world, { method: "GET", path, time: Math.floor(world.clock.now / 1000) - 10_000 });
  assert.equal(reads, 0);
  await asMac(world, { method: "GET", path });
  assert.equal(reads, 1);
});

// Raw connections: what a client that never finishes, or never starts, does to the relay

interface RawResult {
  /** Everything received before the connection ended or the wait did. */
  text: string;
  closed: boolean;
  elapsedMs: number;
}

/**
 * Opens a connection, writes `text`, and waits for the server to close it, for `until` to hold
 * of what has arrived, or for `waitMs` to pass, whichever is first.
 */
function raw(world: World, text: string, waitMs: number, until?: (received: string) => boolean): Promise<RawResult> {
  const { port } = new URL(world.url);
  return new Promise((resolve) => {
    const started = Date.now();
    const chunks: Buffer[] = [];
    const socket = connect(Number(port), "127.0.0.1", () => socket.write(text));
    const done = (closed: boolean): void => {
      clearTimeout(timer);
      socket.destroy();
      resolve({ text: Buffer.concat(chunks).toString("utf8"), closed, elapsedMs: Date.now() - started });
    };
    const timer = setTimeout(() => done(false), waitMs);
    socket.on("data", (chunk) => {
      chunks.push(chunk);
      if (until?.(Buffer.concat(chunks).toString("utf8"))) done(false);
    });
    socket.on("close", () => done(true));
    socket.on("error", () => done(true));
  });
}

const head = (method: string, path: string, headers: Record<string, string>): string =>
  `${method} ${path} HTTP/1.1\r\nhost: relay\r\n${Object.entries(headers).map(([k, v]) => `${k}: ${v}\r\n`).join("")}\r\n`;

test("a declared Content-Length over the limit is answered 413 at once, without waiting for any of the body", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const attempts = [
    head("POST", "/v1/pairings", { authorization: `Bearer ${ADMIN_TOKEN}`, "content-length": "16385" }),
    head("POST", "/v1/tick", { "content-length": "99999999999" }),
    head("POST", `/v1/pairings/${pairing.id}/enroll`, { "content-length": "16385" }),
    head("GET", `/v1/pairings/${pairing.id}/decisions`, { "content-length": "16385" }),
    head("PUT", `/v1/pairings/${pairing.id}/snapshot`, { "content-length": String(1024 * 1024 + 1) }),
  ];
  for (const text of attempts) {
    const result = await raw(world, text, 3000, (received) => received.endsWith("}"));
    assert.match(result.text, /^HTTP\/1\.1 413 /, text.split("\r\n")[0]);
    assert.ok(result.text.endsWith('{"error":"too_large"}'), result.text);
    assert.ok(result.elapsedMs < 2500, `answered in ${result.elapsedMs} ms`);
  }
});

test("a declared Content-Length at the limit is not refused up front", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const small = await raw(world, head("POST", "/v1/tick", { authorization: `Bearer ${TICK_TOKEN}`, "content-length": "16384" }), 400);
  assert.equal(small.text, "", "the relay waits for the body it was told to expect");
  const pairing = await active(world);
  const snapshot = await raw(
    world,
    head("PUT", `/v1/pairings/${pairing.id}/snapshot`, { "content-length": String(1024 * 1024) }),
    400,
  );
  assert.equal(snapshot.text, "", "the snapshot route's limit is 1 MiB");
});

test("a request whose headers declare an oversize body gets 413 even though the body is never sent in full", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  // A tiny body under a huge declared length: the answer comes from the header, so the client
  // is not left waiting for bytes it never intends to send.
  const result = await raw(world, `${head("POST", "/v1/pairings", { "content-length": "5000000" })}{}`, 3000, (r) => r.endsWith("}"));
  assert.match(result.text, /^HTTP\/1\.1 413 /);
  assert.ok(result.elapsedMs < 2500, `answered in ${result.elapsedMs} ms`);
});

test("an enrollment with no token, or one that is not the base64url of 32 bytes, never reads a pairing", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await offer(world);
  let lookups = 0;
  const original = world.store.getPairing.bind(world.store);
  world.store.getPairing = (id) => {
    lookups += 1;
    return original(id);
  };
  const path = `/v1/pairings/${pairing.id}/enroll`;
  const body = { phoneSigning: b64(world.phone.publicKey), hello: b64("hello") };
  const refused: (string | undefined)[] = [
    undefined,
    "",
    "short",
    randomBytes(31).toString("base64url"),
    randomBytes(33).toString("base64url"),
    randomBytes(32).toString("base64"),
    `${randomBytes(32).toString("base64url")}=`,
    "!".repeat(43),
    ADMIN_TOKEN,
  ];
  for (const bearer of refused) {
    const result = await call(world, { method: "POST", path, body, ...(bearer === undefined ? {} : { bearer }) });
    assert.deepEqual([result.status, result.body], [401, { error: "unauthorized" }], String(bearer));
  }
  assert.equal(lookups, 0);

  const wrong = await call(world, { method: "POST", path, body, bearer: randomBytes(32).toString("base64url") });
  assert.equal(wrong.status, 401);
  assert.equal(lookups, 1);
  assert.equal((await call(world, { method: "POST", path, body, bearer: pairing.token })).status, 204);
});

test("a body with a __proto__ key, or constructor and prototype keys, reaches no prototype", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/island`;

  const withProto = '{"command":"update","ideas":1,"signIns":0,"__proto__":{"polluted":true,"command":"end"}}';
  assert.equal((await asMac(world, { method: "POST", path, body: withProto })).status, 200);
  const withConstructor = '{"command":"update","ideas":1,"signIns":0,"constructor":{"prototype":{"polluted":true}}}';
  assert.equal((await asMac(world, { method: "POST", path, body: withConstructor })).status, 200);
  assert.equal(({} as Record<string, unknown>)["polluted"], undefined);
  assert.equal(Object.prototype.hasOwnProperty.call(Object.prototype, "polluted"), false);

  // A prototype key is not a stand-in for a field the route needs.
  for (const body of ['{"__proto__":{"command":"update","ideas":1,"signIns":0}}', '{"__proto__":null}']) {
    const result = await asMac(world, { method: "POST", path, body });
    assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }], body);
  }
});

test("deeply nested arrays and objects are 400 bad_request and the relay keeps serving", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/island`;
  const nest = (depth: number): string => "[".repeat(depth) + "]".repeat(depth);

  for (const body of [
    nest(8000),
    `{"command":"update","ideas":${nest(7000)},"signIns":0}`,
    `{"command":${nest(7000)},"ideas":1,"signIns":0}`,
    '{"a":'.repeat(2500) + "1" + "}".repeat(2500),
  ]) {
    const result = await asMac(world, { method: "POST", path, body });
    assert.deepEqual([result.status, result.body], [400, { error: "bad_request" }], body.slice(0, 40));
  }
  assert.equal((await call(world, { method: "GET", path: "/health" })).status, 200);
  assert.equal((await asMac(world, { method: "POST", path, body: { command: "update", ideas: 1, signIns: 0 } })).status, 200);
});

test("the relay's server gives a client 30 seconds to send a request, and the timeout is the server's own", () => {
  const server = createRelayServer(() => Promise.resolve());
  assert.equal(INBOUND_REQUEST_TIMEOUT_MS, 30_000);
  assert.equal(server.requestTimeout, INBOUND_REQUEST_TIMEOUT_MS);
  assert.ok(server.headersTimeout <= server.requestTimeout);
  server.close();
});

test("a body that never finishes is cut off by the request timeout", async (t) => {
  const world = await startWorld({ serve: { requestTimeoutMs: 300, checkIntervalMs: 50 } });
  t.after(() => world.close());
  const pairing = await active(world);
  const path = `/v1/pairings/${pairing.id}/island`;

  const stalled = await raw(world, `${head("POST", path, { "content-length": "100" })}{"command"`, 6000);
  assert.equal(stalled.closed, true, "the relay held the connection open");
  assert.ok(stalled.elapsedMs >= 250, `cut off after ${stalled.elapsedMs} ms`);
  assert.ok(stalled.elapsedMs < 5000, `cut off after ${stalled.elapsedMs} ms`);
  assert.ok(stalled.text === "" || stalled.text.startsWith("HTTP/1.1 408 "), stalled.text);
  assert.equal((await call(world, { method: "GET", path: "/health" })).status, 200);
});

test("a chunked body that never ends is cut off too", async (t) => {
  const world = await startWorld({ serve: { requestTimeoutMs: 300, checkIntervalMs: 50 } });
  t.after(() => world.close());
  const stalled = await raw(world, `${head("POST", "/v1/pairings", { "transfer-encoding": "chunked", authorization: `Bearer ${ADMIN_TOKEN}` })}5\r\n{\"a\"\r\n`, 6000);
  assert.equal(stalled.closed, true);
  assert.ok(stalled.elapsedMs < 5000, `cut off after ${stalled.elapsedMs} ms`);
});
