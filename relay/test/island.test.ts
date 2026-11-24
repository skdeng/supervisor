import assert from "node:assert/strict";
import test from "node:test";
import {
  ACTIVITY_LIFETIME_MS,
  IDLE_ISLAND,
  MAC_SILENCE_MS,
  deliveryOf,
  isLive,
  nextTimestamp,
  planCommand,
  presenceStep,
  tickAction,
  type IslandState,
  type PushTargets,
} from "../src/island.js";

const NOW = 1_763_900_000_000;
const SECONDS = NOW / 1000;
const START = "aa".repeat(32);
const DEVICE = "bb".repeat(32);
const CHANNEL = "Y2hhbm5lbA";
const counts = { ideas: 3, signIns: 1 };

const withActivities: PushTargets = {
  startToken: START,
  deviceToken: DEVICE,
  activitiesEnabled: true,
  channelId: CHANNEL,
};
const live: IslandState = {
  live: true,
  startedAt: NOW - 60_000,
  ideas: 2,
  signIns: 0,
  asleep: false,
  lastTimestamp: SECONDS - 60,
};
/** Live for two hours, so the activity's own start is not what the Mac's silence is measured from. */
const running: IslandState = { ...live, startedAt: NOW - 2 * 60 * 60 * 1000 };

test("an activity is live for exactly 8 hours from its start", () => {
  const island: IslandState = { ...IDLE_ISLAND, live: true, startedAt: NOW };
  assert.equal(isLive(island, NOW), true);
  assert.equal(isLive(island, NOW + ACTIVITY_LIFETIME_MS - 1), true);
  assert.equal(isLive(island, NOW + ACTIVITY_LIFETIME_MS), false);
  assert.equal(isLive({ ...island, live: false }, NOW), false);
});

test("a timestamp is the later of now and one above the last sent", () => {
  assert.equal(nextTimestamp(0, NOW), SECONDS);
  assert.equal(nextTimestamp(SECONDS - 1, NOW), SECONDS);
  assert.equal(nextTimestamp(SECONDS, NOW), SECONDS + 1);
  assert.equal(nextTimestamp(SECONDS + 5, NOW), SECONDS + 6);
  assert.equal(nextTimestamp(SECONDS + 5, NOW + 20_000), SECONDS + 20);
});

test("start with a start token and Live Activities enabled starts an activity and records it", () => {
  const plan = planCommand(withActivities, IDLE_ISLAND, "start", counts, NOW);
  assert.deepEqual(plan.primary, {
    kind: "startActivity",
    token: START,
    content: { ideas: 3, signIns: 1, macAsleep: false },
    timestamp: SECONDS,
  });
  assert.equal(plan.after, null);
  assert.deepEqual(plan.apply(IDLE_ISLAND), {
    live: true,
    startedAt: NOW,
    ideas: 3,
    signIns: 1,
    asleep: false,
    lastTimestamp: SECONDS,
  });
});

test("start starts another activity even when one is believed live, since the Mac decides when", () => {
  const plan = planCommand(withActivities, live, "start", counts, NOW);
  assert.equal(plan.primary?.kind, "startActivity");
  assert.equal(plan.apply(live).startedAt, NOW);
});

test("start without a start token alerts the device token with a badge of the idea count", () => {
  const plan = planCommand({ ...withActivities, startToken: null }, IDLE_ISLAND, "start", counts, NOW);
  assert.deepEqual(plan.primary, { kind: "alert", token: DEVICE, badge: 3 });
  const next = plan.apply(IDLE_ISLAND);
  assert.equal(next.live, false);
  assert.deepEqual([next.ideas, next.signIns, next.lastTimestamp], [3, 1, 0]);
});

test("start with a start token but Live Activities disabled alerts the device token", () => {
  const plan = planCommand({ ...withActivities, activitiesEnabled: false }, IDLE_ISLAND, "start", counts, NOW);
  assert.deepEqual(plan.primary, { kind: "alert", token: DEVICE, badge: 3 });
});

test("start with no device token and no start token pushes nothing", () => {
  const targets: PushTargets = { startToken: null, deviceToken: null, activitiesEnabled: false, channelId: null };
  const plan = planCommand(targets, IDLE_ISLAND, "start", counts, NOW);
  assert.equal(plan.primary, null);
  assert.deepEqual([plan.apply(IDLE_ISLAND).ideas, plan.apply(IDLE_ISLAND).signIns], [3, 1]);
});

test("update while an activity is live is a channel update", () => {
  const plan = planCommand(withActivities, live, "update", counts, NOW);
  assert.deepEqual(plan.primary, {
    kind: "channelUpdate",
    content: { ideas: 3, signIns: 1, macAsleep: false },
    timestamp: SECONDS,
  });
  assert.equal(plan.after, null);
  assert.deepEqual(plan.apply(live), { ...live, ideas: 3, signIns: 1, lastTimestamp: SECONDS });
});

test("update and end follow the live activity whatever the phone has since reported about its tokens", () => {
  const gone: PushTargets[] = [
    { ...withActivities, startToken: null },
    { ...withActivities, activitiesEnabled: false },
    { ...withActivities, startToken: null, activitiesEnabled: false },
    { startToken: null, deviceToken: null, activitiesEnabled: false, channelId: CHANNEL },
  ];
  for (const targets of gone) {
    assert.equal(planCommand(targets, live, "update", counts, NOW).primary?.kind, "channelUpdate");
    assert.equal(planCommand(targets, live, "end", counts, NOW).primary?.kind, "channelEnd");
  }
});

test("update and end leave the channel alone unless an activity is live and the pairing has a channel", () => {
  const expired: IslandState = { ...live, startedAt: NOW - ACTIVITY_LIFETIME_MS };
  const cases: [IslandState, PushTargets][] = [
    [IDLE_ISLAND, withActivities],
    [expired, withActivities],
    [live, { ...withActivities, channelId: null }],
  ];
  for (const [island, targets] of cases) {
    assert.deepEqual(planCommand(targets, island, "update", counts, NOW).primary, { kind: "badge", token: DEVICE, badge: 3 });
    assert.deepEqual(planCommand(targets, island, "end", counts, NOW).primary, { kind: "badge", token: DEVICE, badge: 0 });
  }
});

test("update with no device token and no live activity pushes nothing", () => {
  const plan = planCommand({ ...withActivities, startToken: null, deviceToken: null }, IDLE_ISLAND, "update", counts, NOW);
  assert.equal(plan.primary, null);
});

test("end while an activity is live ends the channel and then clears the badge", () => {
  const plan = planCommand(withActivities, live, "end", { ideas: 0, signIns: 0 }, NOW);
  assert.deepEqual(plan.primary, {
    kind: "channelEnd",
    content: { ideas: 0, signIns: 0, macAsleep: false },
    timestamp: SECONDS,
  });
  assert.deepEqual(plan.after, { kind: "badge", token: DEVICE, badge: 0 });
  assert.equal(plan.apply(live).live, false);
});

test("end while an activity is live but no device token is on file skips the badge", () => {
  const plan = planCommand({ ...withActivities, deviceToken: null }, live, "end", counts, NOW);
  assert.equal(plan.primary?.kind, "channelEnd");
  assert.equal(plan.after, null);
});

test("end without a live activity clears the badge and marks the island ended", () => {
  const plan = planCommand(withActivities, IDLE_ISLAND, "end", counts, NOW);
  assert.deepEqual(plan.primary, { kind: "badge", token: DEVICE, badge: 0 });
  assert.equal(plan.after, null);
  assert.equal(plan.apply(IDLE_ISLAND).live, false);

  const none = planCommand({ ...withActivities, deviceToken: null }, IDLE_ISLAND, "end", counts, NOW);
  assert.equal(none.primary, null);
});

test("every command is proof the Mac is awake", () => {
  const asleep: IslandState = { ...live, asleep: true };
  for (const command of ["start", "update", "end"] as const) {
    assert.equal(planCommand(withActivities, asleep, command, counts, NOW).apply(asleep).asleep, false, command);
  }
});

test("a plan applied to a newer state keeps what the newer state decided", () => {
  // A tick retired the activity after the command read it: an update must not bring it back,
  // while a start is the Mac's word that a new one exists.
  const retired: IslandState = { ...live, live: false, lastTimestamp: SECONDS + 40 };
  const update = planCommand(withActivities, live, "update", counts, NOW);
  assert.deepEqual(update.apply(retired), { ...retired, ideas: 3, signIns: 1, lastTimestamp: SECONDS + 40 });
  const start = planCommand(withActivities, live, "start", counts, NOW);
  assert.deepEqual(start.apply(retired), {
    live: true,
    startedAt: NOW,
    ideas: 3,
    signIns: 1,
    asleep: false,
    lastTimestamp: SECONDS + 40,
  });
});

test("each push to the channel is stamped above the last one sent there", () => {
  const sentThisSecond: IslandState = { ...live, lastTimestamp: SECONDS };
  const plan = planCommand(withActivities, sentThisSecond, "update", counts, NOW);
  assert.equal(plan.primary && "timestamp" in plan.primary ? plan.primary.timestamp : null, SECONDS + 1);
  assert.equal(plan.apply(sentThisSecond).lastTimestamp, SECONDS + 1);

  const ahead: IslandState = { ...live, lastTimestamp: SECONDS + 9 };
  const later = planCommand(withActivities, ahead, "end", counts, NOW);
  assert.equal(later.primary && "timestamp" in later.primary ? later.primary.timestamp : null, SECONDS + 10);
});

test("a device push does not move the channel's timestamp", () => {
  const plan = planCommand({ ...withActivities, channelId: null }, live, "update", counts, NOW);
  assert.equal(plan.primary?.kind, "badge");
  assert.equal(plan.apply(live).lastTimestamp, live.lastTimestamp);
});

test("a channel or activity push is delivered as `activity` and a device push as `alert`", () => {
  const content = { ideas: 0, signIns: 0, macAsleep: false };
  assert.equal(deliveryOf({ kind: "startActivity", token: START, content, timestamp: 1 }), "activity");
  assert.equal(deliveryOf({ kind: "channelUpdate", content, timestamp: 1 }), "activity");
  assert.equal(deliveryOf({ kind: "channelEnd", content, timestamp: 1 }), "activity");
  assert.equal(deliveryOf({ kind: "alert", token: DEVICE, badge: 1 }), "alert");
  assert.equal(deliveryOf({ kind: "badge", token: DEVICE, badge: 1 }), "alert");
});

test("the presence step carries the last counts with the asleep flag", () => {
  assert.deepEqual(presenceStep(live, true, 77), {
    kind: "channelUpdate",
    content: { ideas: 2, signIns: 0, macAsleep: true },
    timestamp: 77,
  });
  assert.deepEqual(presenceStep(live, false, 78), {
    kind: "channelUpdate",
    content: { ideas: 2, signIns: 0, macAsleep: false },
    timestamp: 78,
  });
});

test("a tick marks the Mac asleep once it has been silent for 5 minutes while an activity is live", () => {
  assert.equal(tickAction(running, NOW - MAC_SILENCE_MS + 1, NOW), "none");
  assert.equal(tickAction(running, NOW - MAC_SILENCE_MS, NOW), "sleep");
  assert.equal(tickAction(running, NOW - 10 * MAC_SILENCE_MS, NOW), "sleep");
});

test("silence is measured from the later of the Mac's last request and the activity's start", () => {
  const started: IslandState = { ...live, startedAt: NOW - 60_000 };
  assert.equal(tickAction(started, null, NOW), "none");
  assert.equal(tickAction(started, NOW - 2 * MAC_SILENCE_MS, NOW), "none");
  assert.equal(tickAction({ ...started, startedAt: NOW - MAC_SILENCE_MS }, null, NOW), "sleep");
});

test("a tick leaves a Mac that is already marked asleep and is still silent alone", () => {
  assert.equal(tickAction({ ...running, asleep: true }, NOW - 10 * MAC_SILENCE_MS, NOW), "none");
  assert.equal(tickAction(IDLE_ISLAND, null, NOW), "none");
});

test("a tick marks the Mac awake once it has been heard from since it was marked asleep", () => {
  const asleep: IslandState = { ...running, asleep: true };
  assert.equal(tickAction(asleep, NOW - MAC_SILENCE_MS + 1, NOW), "wake");
  assert.equal(tickAction(asleep, NOW - 1000, NOW), "wake");
  assert.equal(tickAction(asleep, NOW - MAC_SILENCE_MS, NOW), "none");
});

test("a tick retires an activity past its 8 hours without a presence push", () => {
  const old: IslandState = { ...live, startedAt: NOW - ACTIVITY_LIFETIME_MS };
  assert.equal(tickAction(old, NOW - 10 * MAC_SILENCE_MS, NOW), "expire");
  assert.equal(tickAction({ ...old, asleep: true }, NOW, NOW), "expire");
});
