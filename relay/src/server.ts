import { Firestore } from "@google-cloud/firestore";
import { apnsBases, createApns } from "./apns.js";
import { createApp } from "./app.js";
import { FirestoreStore } from "./firestoreStore.js";
import { consoleLogger } from "./log.js";
import { createRelayServer } from "./serve.js";

function required(name: string): string {
  const value = process.env[name];
  if (value === undefined || value === "") throw new Error(`${name} is not set`);
  return value;
}

/** Secret Manager mounts keep a key's line breaks; an environment variable set by hand often holds them as `\n`. */
function pemText(text: string): string {
  return text.includes("\n") ? text : text.replace(/\\n/g, "\n");
}

function apnsEnvironment(): "sandbox" | "production" {
  const value = required("APNS_ENV");
  if (value !== "sandbox" && value !== "production") {
    throw new Error("APNS_ENV must be sandbox or production");
  }
  return value;
}

const log = consoleLogger;
const store = new FirestoreStore(new Firestore());
const apns = createApns(
  {
    keyPem: pemText(required("APNS_KEY")),
    keyId: required("APNS_KEY_ID"),
    teamId: required("APNS_TEAM_ID"),
    bundleId: required("APNS_BUNDLE_ID"),
    // APNS_BROADCAST_HOST names the host that takes channel pushes when it is not the regular push host.
    ...apnsBases(apnsEnvironment(), process.env["APNS_BROADCAST_HOST"] || undefined),
  },
  { store, clock: Date.now, log },
);
const app = createApp({
  store,
  apns,
  clock: Date.now,
  log,
  adminToken: required("ADMIN_TOKEN"),
  tickToken: required("TICK_TOKEN"),
});

const server = createRelayServer(app);

const port = Number(process.env["PORT"] ?? 8080);
server.listen(port, () => log("listening", { port }));

process.on("SIGTERM", () => {
  log("shutting_down");
  server.close(() => {
    apns.close();
    process.exit(0);
  });
});
