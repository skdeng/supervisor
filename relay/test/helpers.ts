import {
  createHash,
  generateKeyPairSync,
  randomBytes,
  sign,
  verify,
  type KeyObject,
} from "node:crypto";
import { Agent, request, type IncomingHttpHeaders, type Server } from "node:http";
import { createServer as createH2Server, type Http2Server, type ServerHttp2Session } from "node:http2";
import type { AddressInfo } from "node:net";
import { createApns, type Apns } from "../src/apns.js";
import { createApp } from "../src/app.js";
import { createRelayServer, type ServeOptions } from "../src/serve.js";
import type { LogFields } from "../src/log.js";
import { MemoryStore } from "../src/store.js";

export const BUNDLE = "com.supervisor.companion";
export const ADMIN_TOKEN = "admin-token-for-tests-0001";
export const TICK_TOKEN = "tick-token-for-tests-00001";
export const START_TOKEN = "ab".repeat(32);
export const DEVICE_TOKEN = "cd".repeat(32);
export const T0 = Date.UTC(2026, 10, 23, 12, 0, 0);

const SECOND = 1000;
export const MINUTE = 60 * SECOND;
export const HOUR = 60 * MINUTE;

// Apple's side

export interface AppleCall {
  method: string;
  path: string;
  headers: IncomingHttpHeaders;
  body: unknown;
}

export interface AppleReply {
  status: number;
  body?: unknown;
  headers?: Record<string, string>;
}

/** What the stub does with a call: answer it, or accept it and never answer. */
export type AppleResponse = AppleReply | "never";

/** A plaintext HTTP/2 server that records what it is sent and answers as Apple's services do on success. */
export class AppleStub {
  readonly calls: AppleCall[] = [];
  /** How many connections have been opened to the stub. */
  sessionCount = 0;
  respond: (call: AppleCall) => AppleResponse;
  private channelCount = 0;
  private readonly sessions = new Set<ServerHttp2Session>();

  private constructor(
    private readonly server: Http2Server,
    readonly origin: string,
  ) {
    this.respond = (call) => {
      if (call.method === "POST" && /^\/1\/apps\/[^/]+\/channels$/.test(call.path)) {
        this.channelCount += 1;
        return { status: 201, headers: { "apns-channel-id": `Y2hhbm5lbC0${this.channelCount}` } };
      }
      return { status: 200 };
    };
  }

  static start(): Promise<AppleStub> {
    return new Promise((resolve) => {
      const server = createH2Server();
      let stub: AppleStub | undefined;
      server.on("session", (session) => {
        if (stub) stub.sessionCount += 1;
        stub?.sessions.add(session);
        session.on("close", () => stub?.sessions.delete(session));
      });
      server.on("stream", (stream, headers) => {
        const chunks: Buffer[] = [];
        stream.on("data", (chunk: Buffer) => chunks.push(chunk));
        stream.on("end", () => {
          const text = Buffer.concat(chunks).toString("utf8");
          const call: AppleCall = {
            method: String(headers[":method"]),
            path: String(headers[":path"]),
            headers,
            body: text === "" ? null : (JSON.parse(text) as unknown),
          };
          stub?.calls.push(call);
          const reply = stub?.respond(call) ?? { status: 500 };
          if (reply === "never") return;
          stream.respond({ ":status": reply.status, ...reply.headers });
          stream.end(reply.body === undefined ? undefined : JSON.stringify(reply.body));
        });
      });
      server.listen(0, "127.0.0.1", () => {
        const { port } = server.address() as AddressInfo;
        stub = new AppleStub(server, `http://127.0.0.1:${port}`);
        resolve(stub);
      });
    });
  }

  /** The calls made to a path, in order. */
  to(path: string | RegExp): AppleCall[] {
    return this.calls.filter((call) => (typeof path === "string" ? call.path === path : path.test(call.path)));
  }

  close(): Promise<void> {
    for (const session of this.sessions) session.destroy();
    return new Promise((resolve) => this.server.close(() => resolve()));
  }
}

// Identities

export interface Identity {
  privateKey: KeyObject;
  /** The raw 32-byte Ed25519 public key. */
  publicKey: Buffer;
}

export function makeIdentity(): Identity {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  return {
    privateKey,
    publicKey: publicKey.export({ format: "der", type: "spki" }).subarray(-32),
  };
}

export type Role = "mac" | "phone";

/** The seven signed lines, written out here rather than imported so the tests do not check the relay against itself. */
export function signedBytes(
  method: string,
  path: string,
  body: Buffer,
  time: number | string,
  nonce: string,
  role: string,
): Buffer {
  const bodyHash = createHash("sha256").update(body).digest("hex");
  return Buffer.from(["SVR1", method, path, bodyHash, String(time), nonce, role].join("\n"), "utf8");
}

export function nonce(): string {
  return randomBytes(16).toString("base64url");
}

// The relay under test

export interface LogEntry {
  event: string;
  fields: LogFields;
}

export interface World {
  url: string;
  store: MemoryStore;
  apple: AppleStub;
  /** Present when the world was started with a separate broadcast host. */
  broadcast: AppleStub | null;
  apns: Apns;
  logs: LogEntry[];
  clock: { now: number };
  mac: Identity;
  phone: Identity;
  /** The public half of the key that signs provider tokens. */
  providerPublicKey: KeyObject;
  /** The keep-alive client every request goes through. */
  agent: Agent;
  advance(ms: number): void;
  close(): Promise<void>;
}

export interface WorldOptions {
  separateBroadcast?: boolean;
  /** How long a request to Apple's stub waits for an answer. */
  appleTimeoutMs?: number;
  /** The relay's own request timeouts. */
  serve?: ServeOptions;
}

export async function startWorld(options: WorldOptions = {}): Promise<World> {
  const apple = await AppleStub.start();
  const broadcast = options.separateBroadcast ? await AppleStub.start() : null;
  const store = new MemoryStore();
  const clock = { now: T0 };
  const logs: LogEntry[] = [];
  const log = (event: string, fields: LogFields = {}): void => {
    logs.push({ event, fields });
  };
  const provider = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const apns = createApns(
    {
      keyPem: provider.privateKey.export({ format: "pem", type: "pkcs8" }).toString(),
      keyId: "KEYID12345",
      teamId: "TEAMID1234",
      bundleId: BUNDLE,
      pushBase: apple.origin,
      broadcastBase: (broadcast ?? apple).origin,
      manageBase: apple.origin,
      ...(options.appleTimeoutMs === undefined ? {} : { requestTimeoutMs: options.appleTimeoutMs }),
    },
    { store, clock: () => clock.now, log },
  );
  const handler = createApp({
    store,
    apns,
    clock: () => clock.now,
    log,
    adminToken: ADMIN_TOKEN,
    tickToken: TICK_TOKEN,
  });
  const server: Server = createRelayServer(handler, options.serve);
  const agent = new Agent({ keepAlive: true });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;

  return {
    url: `http://127.0.0.1:${port}`,
    store,
    apple,
    broadcast,
    apns,
    logs,
    clock,
    mac: makeIdentity(),
    phone: makeIdentity(),
    providerPublicKey: provider.publicKey,
    agent,
    advance(ms) {
      clock.now += ms;
    },
    async close() {
      agent.destroy();
      apns.close();
      server.closeAllConnections();
      await new Promise<void>((resolve) => server.close(() => resolve()));
      await apple.close();
      await broadcast?.close();
    },
  };
}

// Requests

export interface CallOptions {
  method: string;
  path: string;
  /** An object is sent as JSON; a string or buffer is sent as given. */
  body?: unknown;
  bearer?: string;
  /** Signs the request as this device. */
  as?: { role: Role; identity: Identity };
  /** Overrides for what the signature covers or says, to build requests that should be refused. */
  time?: number;
  nonce?: string;
  roleHeader?: string;
  signedPath?: string;
  signedBody?: Buffer;
  /** Flips a bit of the signature. */
  corrupt?: boolean;
  /** Sends the body without a Content-Length, as a chunked upload. */
  chunked?: boolean;
  /** Headers sent as given, after any the helper sets. */
  headers?: Record<string, string>;
}

export interface Result {
  status: number;
  /** The parsed JSON body, or null for an empty one. */
  body: Record<string, unknown> | null;
  text: string;
}

function bodyBytes(body: unknown): Buffer {
  if (body === undefined) return Buffer.alloc(0);
  if (Buffer.isBuffer(body)) return body;
  if (typeof body === "string") return Buffer.from(body, "utf8");
  return Buffer.from(JSON.stringify(body), "utf8");
}

export function call(world: World, options: CallOptions): Promise<Result> {
  const raw = bodyBytes(options.body);
  const headers: Record<string, string> = {};
  if (raw.length > 0 && !options.chunked) headers["content-length"] = String(raw.length);
  if (options.bearer !== undefined) headers["authorization"] = `Bearer ${options.bearer}`;
  if (options.as) {
    const role = options.roleHeader ?? options.as.role;
    const time = options.time ?? Math.floor(world.clock.now / 1000);
    const used = options.nonce ?? nonce();
    const message = signedBytes(
      options.method,
      options.signedPath ?? options.path,
      options.signedBody ?? raw,
      time,
      used,
      options.as.role,
    );
    const signature = sign(null, message, options.as.identity.privateKey);
    if (options.corrupt) signature[0] = (signature[0] ?? 0) ^ 1;
    headers["x-sv-role"] = role;
    headers["x-sv-time"] = String(time);
    headers["x-sv-nonce"] = used;
    headers["x-sv-signature"] = signature.toString("base64");
  }
  Object.assign(headers, options.headers);
  return new Promise((resolve, reject) => {
    const req = request(
      `${world.url}${options.path}`,
      { method: options.method, headers, agent: world.agent },
      (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (chunk: Buffer) => chunks.push(chunk));
        res.on("end", () => {
          const text = Buffer.concat(chunks).toString("utf8");
          resolve({
            status: res.statusCode ?? 0,
            body: text === "" ? null : (JSON.parse(text) as Record<string, unknown>),
            text,
          });
        });
      },
    );
    req.on("error", reject);
    req.end(raw);
  });
}

/** A request signed by the Mac. */
export function asMac(world: World, options: Omit<CallOptions, "as">): Promise<Result> {
  return call(world, { ...options, as: { role: "mac", identity: world.mac } });
}

/** A request signed by the phone. */
export function asPhone(world: World, options: Omit<CallOptions, "as">): Promise<Result> {
  return call(world, { ...options, as: { role: "phone", identity: world.phone } });
}

// Pairing steps

export interface Offer {
  id: string;
  /** The enrollment token as the phone presents it: base64url. */
  token: string;
}

export const b64 = (bytes: Buffer | Uint8Array | string): string => Buffer.from(bytes).toString("base64");

export async function offer(world: World, overrides: { id?: string; expires?: number } = {}): Promise<Offer> {
  const id = overrides.id ?? randomBytes(16).toString("base64url");
  const tokenBytes = randomBytes(32);
  const response = await call(world, {
    method: "POST",
    path: "/v1/pairings",
    bearer: ADMIN_TOKEN,
    body: {
      pairing: id,
      macSigning: b64(world.mac.publicKey),
      enrollmentHash: createHash("sha256").update(tokenBytes).digest("hex"),
      expires: overrides.expires ?? Math.floor(world.clock.now / 1000) + 300,
    },
  });
  if (response.status !== 201) throw new Error(`offer failed: ${response.status}`);
  return { id, token: tokenBytes.toString("base64url") };
}

export async function enroll(world: World, pairing: Offer, hello = Buffer.alloc(120, 7)): Promise<Result> {
  return call(world, {
    method: "POST",
    path: `/v1/pairings/${pairing.id}/enroll`,
    bearer: pairing.token,
    body: { phoneSigning: b64(world.phone.publicKey), hello: b64(hello) },
  });
}

export async function enrolled(world: World): Promise<Offer> {
  const pairing = await offer(world);
  const response = await enroll(world, pairing);
  if (response.status !== 204) throw new Error(`enroll failed: ${response.status}`);
  return pairing;
}

export async function welcome(world: World, id: string, value = Buffer.alloc(48, 9)): Promise<Result> {
  return asMac(world, { method: "PUT", path: `/v1/pairings/${id}/welcome`, body: { welcome: b64(value) } });
}

export async function confirm(world: World, id: string): Promise<Result> {
  return asMac(world, { method: "POST", path: `/v1/pairings/${id}/confirm` });
}

/** A pairing that has been offered, enrolled, given a welcome, and confirmed. */
export async function active(world: World): Promise<Offer> {
  const pairing = await enrolled(world);
  const stored = await welcome(world, pairing.id);
  if (stored.status !== 204) throw new Error(`welcome failed: ${stored.status}`);
  const confirmed = await confirm(world, pairing.id);
  if (confirmed.status !== 204) throw new Error(`confirm failed: ${confirmed.status}`);
  return pairing;
}

export async function registerPush(
  world: World,
  id: string,
  push: { startToken?: string | null; deviceToken?: string | null; activitiesEnabled: boolean },
): Promise<void> {
  const response = await asPhone(world, { method: "PUT", path: `/v1/pairings/${id}/push`, body: push });
  if (response.status !== 204) throw new Error(`push registration failed: ${response.status}`);
}

export function island(
  world: World,
  id: string,
  command: string,
  ideas: number,
  signIns: number,
): Promise<Result> {
  return asMac(world, { method: "POST", path: `/v1/pairings/${id}/island`, body: { command, ideas, signIns } });
}

export function tick(world: World, bearer = TICK_TOKEN): Promise<Result> {
  return call(world, { method: "POST", path: "/v1/tick", bearer });
}

// Reading a provider token

export function decodeProviderToken(
  world: World,
  authorization: string | string[] | undefined,
): { header: Record<string, unknown>; claims: Record<string, unknown>; signatureValid: boolean; token: string } {
  if (typeof authorization !== "string" || !authorization.startsWith("bearer ")) {
    throw new Error("no bearer authorization");
  }
  const token = authorization.slice("bearer ".length);
  const [header = "", claims = "", signature = ""] = token.split(".");
  return {
    token,
    header: JSON.parse(Buffer.from(header, "base64url").toString()) as Record<string, unknown>,
    claims: JSON.parse(Buffer.from(claims, "base64url").toString()) as Record<string, unknown>,
    signatureValid: verify(
      "SHA256",
      Buffer.from(`${header}.${claims}`),
      { key: world.providerPublicKey, dsaEncoding: "ieee-p1363" },
      Buffer.from(signature, "base64url"),
    ),
  };
}
