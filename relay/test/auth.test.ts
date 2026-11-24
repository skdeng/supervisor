import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import test from "node:test";
import {
  bearerToken,
  enrollmentTokenHash,
  readSignedHeaders,
  safeEqual,
  withinClockAllowance,
} from "../src/auth.js";

const signature = Buffer.alloc(64, 1).toString("base64");
const valid = {
  "x-sv-role": "mac",
  "x-sv-time": "1763900000",
  "x-sv-nonce": "c3VwZXJ2aXNvci1ub25jZQ",
  "x-sv-signature": signature,
};

test("a complete, well-formed set of signature headers parses", () => {
  const parsed = readSignedHeaders(valid);
  assert.equal(parsed?.role, "mac");
  assert.equal(parsed?.time, "1763900000");
  assert.equal(parsed?.nonce, "c3VwZXJ2aXNvci1ub25jZQ");
  assert.equal(parsed?.signature.length, 64);
});

test("nonces that fail the pattern are refused, a trailing line feed included", () => {
  const refused = [
    "short",
    "a".repeat(15),
    "a".repeat(65),
    "c3VwZXJ2aXNvci1ub25jZQ\n",
    "\nc3VwZXJ2aXNvci1ub25jZQ",
    "c3VwZXJ2aXNvci1ub25j\nQ",
    "c3VwZXJ2aXNvci1ub25jZQ=",
    "c3VwZXJ2aXNvci1ub25jZ+Q",
    "c3VwZXJ2aXNvci1ub25jZ Q",
  ];
  for (const nonce of refused) {
    assert.equal(readSignedHeaders({ ...valid, "x-sv-nonce": nonce }), null, JSON.stringify(nonce));
  }
  assert.notEqual(readSignedHeaders({ ...valid, "x-sv-nonce": "a".repeat(16) }), null);
  assert.notEqual(readSignedHeaders({ ...valid, "x-sv-nonce": "a".repeat(64) }), null);
});

test("the role must be exactly mac or phone", () => {
  for (const role of ["MAC", "Mac", "mac ", "admin", "", "mac\n"]) {
    assert.equal(readSignedHeaders({ ...valid, "x-sv-role": role }), null, JSON.stringify(role));
  }
  assert.equal(readSignedHeaders({ ...valid, "x-sv-role": "phone" })?.role, "phone");
});

test("the time must be a plain decimal integer", () => {
  for (const time of ["", "+5", "-5", "05", "1e3", " 5", "5 ", "5.0", "1763900000\n", "1".repeat(13)]) {
    assert.equal(readSignedHeaders({ ...valid, "x-sv-time": time }), null, JSON.stringify(time));
  }
  assert.notEqual(readSignedHeaders({ ...valid, "x-sv-time": "0" }), null);
});

test("the signature must be canonical base64 of 64 bytes", () => {
  for (const bad of ["", "AAAA", Buffer.alloc(63).toString("base64"), Buffer.alloc(65).toString("base64"), `${signature}\n`]) {
    assert.equal(readSignedHeaders({ ...valid, "x-sv-signature": bad }), null);
  }
  for (const name of Object.keys(valid)) {
    const { [name as keyof typeof valid]: _removed, ...rest } = valid;
    assert.equal(readSignedHeaders(rest), null, `missing ${name}`);
  }
});

test("the time allowance is 300 seconds either way", () => {
  const now = 1_763_900_000_500;
  assert.equal(withinClockAllowance("1763900000", now), true);
  assert.equal(withinClockAllowance(String(1_763_900_000 + 300), now), true);
  assert.equal(withinClockAllowance(String(1_763_900_000 + 301), now), false);
  assert.equal(withinClockAllowance(String(1_763_900_000 - 300), now), true);
  assert.equal(withinClockAllowance(String(1_763_900_000 - 301), now), false);
});

test("an enrollment token hashes as the Mac registered it: SHA-256 of the decoded bytes, in hex", () => {
  const bytes = randomBytes(32);
  const expected = createHash("sha256").update(bytes).digest("hex");
  assert.equal(enrollmentTokenHash(bytes.toString("base64url")), expected);
});

test("an enrollment token that is not canonical base64url has no hash", () => {
  const bytes = randomBytes(32);
  const standard = Buffer.from([0xfb, 0xff, 0xfe, ...bytes]).toString("base64");
  for (const token of ["", "!", `${bytes.toString("base64url")}=`, standard, "A", "AB\n", "a".repeat(129)]) {
    assert.equal(enrollmentTokenHash(token), null, JSON.stringify(token));
  }
});

test("bearer tokens are read from a single-space Authorization header", () => {
  assert.equal(bearerToken("Bearer abc"), "abc");
  assert.equal(bearerToken("bearer abc"), "abc");
  for (const header of [undefined, "", "Bearer", "Bearer ", "Bearer a b", "Basic abc", "Bearer  abc", "Bearer abc\n"]) {
    assert.equal(bearerToken(header), null, JSON.stringify(header));
  }
});

test("safeEqual is true only for equal strings, whatever their lengths", () => {
  assert.equal(safeEqual("secret-value", "secret-value"), true);
  assert.equal(safeEqual("secret-value", "secret-valuf"), false);
  assert.equal(safeEqual("secret-value", "secret-valu"), false);
  assert.equal(safeEqual("", "secret"), false);
  assert.equal(safeEqual("", ""), true);
});
