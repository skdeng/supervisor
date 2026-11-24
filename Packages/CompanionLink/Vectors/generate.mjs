// Writes relay-request.json: one signed relay request with every input and the exact bytes
// that were signed. The Swift package's tests and the relay's tests both check their own
// implementation against it. The key is derived from a fixed seed and Ed25519 signing is
// deterministic, so running this again writes the same file.
//
//   node Packages/CompanionLink/Vectors/generate.mjs
import { createHash, createPrivateKey, createPublicKey, sign } from "node:crypto";
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const seed = createHash("sha256").update("SuperVisor companion test vector seed").digest();
const pkcs8 = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]);
const privateKey = createPrivateKey({ key: pkcs8, format: "der", type: "pkcs8" });
const publicKey = createPublicKey(privateKey).export({ format: "der", type: "spki" }).subarray(-32);

const request = {
  method: "PUT",
  path: "/v1/pairings/Zm9vYmFyYmF6cXV4MTIzNA/snapshot?revision=1763900000000",
  body: Buffer.from('{"frame":"AAEC","island":{"ideas":2,"signIns":1}}', "utf8"),
  time: 1763900000,
  nonce: "c3VwZXJ2aXNvci1ub25jZQ",
  role: "mac",
};

const bodyHash = createHash("sha256").update(request.body).digest("hex");
const canonical = [
  "SVR1",
  request.method,
  request.path,
  bodyHash,
  String(request.time),
  request.nonce,
  request.role,
].join("\n");
const signature = sign(null, Buffer.from(canonical, "utf8"), privateKey);

const vector = {
  publicKey: publicKey.toString("base64"),
  method: request.method,
  path: request.path,
  body: request.body.toString("base64"),
  time: request.time,
  nonce: request.nonce,
  role: request.role,
  canonical,
  signature: signature.toString("base64"),
};

const target = fileURLToPath(new URL("./relay-request.json", import.meta.url));
writeFileSync(target, JSON.stringify(vector, null, 2) + "\n");
