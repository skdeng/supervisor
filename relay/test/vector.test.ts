import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { request } from "node:http";
import test from "node:test";
import { canonical, signedMessage, verifySignature, type SignedHeaders } from "../src/auth.js";
import { newPairing } from "../src/store.js";
import { signedBytes, startWorld } from "./helpers.js";

interface Vector {
  publicKey: string;
  method: string;
  path: string;
  body: string;
  time: number;
  nonce: string;
  role: "mac" | "phone";
  canonical: string;
  signature: string;
}

const vector = JSON.parse(
  readFileSync(new URL("../../../Packages/CompanionLink/Vectors/relay-request.json", import.meta.url), "utf8"),
) as Vector;

const publicKey = Buffer.from(vector.publicKey, "base64");
const signature = Buffer.from(vector.signature, "base64");
const body = Buffer.from(vector.body, "base64");

function messageFor(overrides: Partial<{ method: string; path: string; body: Buffer; time: string; nonce: string; role: "mac" | "phone" }> = {}): Buffer {
  return canonical(
    overrides.method ?? vector.method,
    overrides.path ?? vector.path,
    overrides.body ?? body,
    overrides.time ?? String(vector.time),
    overrides.nonce ?? vector.nonce,
    overrides.role ?? vector.role,
  );
}

test("the canonical string built from the vector's inputs equals the vector's", () => {
  assert.equal(messageFor().toString("utf8"), vector.canonical);
  assert.equal(
    signedBytes(vector.method, vector.path, body, vector.time, vector.nonce, vector.role).toString("utf8"),
    vector.canonical,
  );
});

test("the vector's signature verifies against the vector's public key", () => {
  assert.equal(publicKey.length, 32);
  assert.equal(verifySignature(publicKey, Buffer.from(vector.canonical, "utf8"), signature), true);
  assert.equal(verifySignature(publicKey, messageFor(), signature), true);
});

test("changing any single input of the vector breaks the signature", () => {
  const lastDigit = vector.path.length - 1;
  const changedPath = `${vector.path.slice(0, lastDigit)}2`;
  const changedId = vector.path.replace("Zm9v", "Zm9w");
  const flippedBody = Buffer.from(body);
  flippedBody[0] = (flippedBody[0] ?? 0) ^ 1;
  const variants: Record<string, Buffer> = {
    "last character of the query": messageFor({ path: changedPath }),
    "a character of the pairing id": messageFor({ path: changedId }),
    "the query removed": messageFor({ path: vector.path.split("?")[0] ?? "" }),
    "the method": messageFor({ method: "POST" }),
    "one bit of the body": messageFor({ body: flippedBody }),
    "the time": messageFor({ time: String(vector.time + 1) }),
    "the nonce": messageFor({ nonce: `${vector.nonce.slice(0, -1)}A` }),
    "the role": messageFor({ role: "phone" }),
  };
  for (const [name, message] of Object.entries(variants)) {
    assert.notEqual(message.toString("utf8"), vector.canonical, name);
    assert.equal(verifySignature(publicKey, message, signature), false, name);
  }
});

test("signedMessage builds the vector's bytes from parsed headers", () => {
  const headers: SignedHeaders = { role: vector.role, time: String(vector.time), nonce: vector.nonce, signature };
  assert.equal(signedMessage(vector.method, vector.path, body, headers)?.toString("utf8"), vector.canonical);
});

test("signedMessage refuses any line that carries a line feed", () => {
  const headers: SignedHeaders = { role: "mac", time: "1763900000", nonce: "c3VwZXJ2aXNvci1ub25jZQ", signature };
  assert.equal(signedMessage("PUT", "/v1/pairings/x\nGET", body, headers), null);
  assert.equal(signedMessage("PUT\nGET", "/v1/pairings/x", body, headers), null);
  assert.equal(signedMessage("PUT", "/v1/pairings/x", body, { ...headers, nonce: "abcdefghijklmnop\nmac" }), null);
  assert.equal(signedMessage("PUT", "/v1/pairings/x", body, { ...headers, time: "1\n2" }), null);
});

test("the relay accepts the vector's request over HTTP, query included, and refuses it with one character changed", async (t) => {
  const world = await startWorld();
  t.after(() => world.close());
  world.clock.now = vector.time * 1000;
  const id = "Zm9vYmFyYmF6cXV4MTIzNA";
  await world.store.createPairing(
    newPairing({ id, macSigning: publicKey, enrollmentHash: "0".repeat(64), expires: vector.time + 300, now: world.clock.now }),
    4,
  );

  const send = (path: string): Promise<{ status: number; text: string }> =>
    new Promise((resolve, reject) => {
      const req = request(
        `${world.url}${path}`,
        {
          method: vector.method,
          agent: false,
          headers: {
            "content-length": String(body.length),
            "x-sv-role": vector.role,
            "x-sv-time": String(vector.time),
            "x-sv-nonce": vector.nonce,
            "x-sv-signature": vector.signature,
          },
        },
        (res) => {
          const chunks: Buffer[] = [];
          res.on("data", (chunk: Buffer) => chunks.push(chunk));
          res.on("end", () => resolve({ status: res.statusCode ?? 0, text: Buffer.concat(chunks).toString() }));
        },
      );
      req.on("error", reject);
      req.end(body);
    });

  // The pairing is not yet active, so a request that passes authentication is refused at the
  // gate with 409; a request that fails it is 401.
  const changed = await send(`${vector.path.slice(0, -1)}2`);
  assert.deepEqual([changed.status, changed.text], [401, '{"error":"unauthorized"}']);
  const accepted = await send(vector.path);
  assert.deepEqual([accepted.status, accepted.text], [409, '{"error":"conflict"}']);
});
