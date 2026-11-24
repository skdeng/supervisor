// The Mac decides when the phone's Live Activity starts, changes, and ends. These functions
// turn one command, or the passage of time, into the pushes to send and the island state that
// follows. They read no clock and make no request; the caller sends the pushes and stores the
// state.

/** iOS ends a Live Activity 8 hours after it starts. */
export const ACTIVITY_LIFETIME_MS = 8 * 60 * 60 * 1000;

/** How long the Mac may send nothing, while an activity is live, before the phone is told. */
export const MAC_SILENCE_MS = 5 * 60 * 1000;

export type Command = "start" | "update" | "end";

export function isCommand(value: unknown): value is Command {
  return value === "start" || value === "update" || value === "end";
}

export interface IslandState {
  /** The relay believes an activity it started is on the phone. */
  live: boolean;
  /** Milliseconds since 1970 at which the live activity started; 0 before the first. */
  startedAt: number;
  /** The counts of the last push Apple accepted. */
  ideas: number;
  signIns: number;
  /** The phone has been told the Mac has gone quiet. */
  asleep: boolean;
  /** The `timestamp`, in seconds, of the last push Apple accepted for the pairing's channel; 0 before the first. */
  lastTimestamp: number;
}

export const IDLE_ISLAND: IslandState = {
  live: false,
  startedAt: 0,
  ideas: 0,
  signIns: 0,
  asleep: false,
  lastTimestamp: 0,
};

/** The Live Activity's content state, keyed as `ios/Shared/WaitingAttributes.swift` declares them. */
export interface ContentState {
  ideas: number;
  signIns: number;
  macAsleep: boolean;
}

export interface PushTargets {
  startToken: string | null;
  deviceToken: string | null;
  activitiesEnabled: boolean;
  channelId: string | null;
}

/** Steps that reach the activity carry the `timestamp` ActivityKit orders them by. */
export type Step =
  | { kind: "startActivity"; token: string; content: ContentState; timestamp: number }
  | { kind: "channelUpdate"; content: ContentState; timestamp: number }
  | { kind: "channelEnd"; content: ContentState; timestamp: number }
  | { kind: "alert"; token: string; badge: number }
  | { kind: "badge"; token: string; badge: number };

export interface Plan {
  /** The push that carries the command; null when the phone has nothing to push to. */
  primary: Step | null;
  /** A push that follows a successful primary one and whose failure changes nothing. */
  after: Step | null;
  /**
   * The island state once the primary push, if any, is accepted. It is a function of the state
   * it is applied to, so a write that lost a race can be applied again to what won.
   */
  apply(island: IslandState): IslandState;
}

export function isLive(island: IslandState, now: number): boolean {
  return island.live && now - island.startedAt < ACTIVITY_LIFETIME_MS;
}

/** A timestamp, in seconds, above the last one sent and no earlier than now. */
export function nextTimestamp(last: number, now: number): number {
  return Math.max(last + 1, Math.floor(now / 1000));
}

export function planCommand(
  targets: PushTargets,
  island: IslandState,
  command: Command,
  counts: { ideas: number; signIns: number },
  now: number,
): Plan {
  const timestamp = nextTimestamp(island.lastTimestamp, now);
  const content: ContentState = { ideas: counts.ideas, signIns: counts.signIns, macAsleep: false };
  // Every command shows the phone the Mac's current counts, and a command from the Mac is proof
  // that it is awake.
  const reported = (state: IslandState): IslandState => ({
    ...state,
    ideas: counts.ideas,
    signIns: counts.signIns,
    asleep: false,
  });
  const pushed = (state: IslandState): IslandState => ({
    ...reported(state),
    lastTimestamp: Math.max(state.lastTimestamp, timestamp),
  });
  const device = targets.deviceToken;
  // An activity that is live is reached through its channel, whatever the phone has since
  // reported about its tokens.
  const reachable = isLive(island, now) && targets.channelId !== null;

  switch (command) {
    case "start":
      if (targets.startToken !== null && targets.activitiesEnabled) {
        return {
          primary: { kind: "startActivity", token: targets.startToken, content, timestamp },
          after: null,
          apply: (state) => ({ ...pushed(state), live: true, startedAt: now }),
        };
      }
      return {
        primary: device === null ? null : { kind: "alert", token: device, badge: counts.ideas },
        after: null,
        apply: reported,
      };

    case "update":
      if (reachable) {
        return { primary: { kind: "channelUpdate", content, timestamp }, after: null, apply: pushed };
      }
      return {
        primary: device === null ? null : { kind: "badge", token: device, badge: counts.ideas },
        after: null,
        apply: reported,
      };

    case "end": {
      const clearBadge: Step | null = device === null ? null : { kind: "badge", token: device, badge: 0 };
      if (reachable) {
        return {
          primary: { kind: "channelEnd", content, timestamp },
          after: clearBadge,
          apply: (state) => ({ ...pushed(state), live: false }),
        };
      }
      return { primary: clearBadge, after: null, apply: (state) => ({ ...reported(state), live: false }) };
    }
  }
}

export type TickAction = "none" | "expire" | "sleep" | "wake";

/**
 * What a periodic tick does for one pairing: retire an activity iOS has already ended, tell the
 * phone the Mac has gone quiet, or tell it the Mac is back. The flag follows the Mac's silence:
 * silent for 5 minutes, measured from the later of the Mac's last request and the activity's
 * start, means asleep.
 */
export function tickAction(island: IslandState, macSeenAt: number | null, now: number): TickAction {
  if (!island.live) return "none";
  if (!isLive(island, now)) return "expire";
  const lastHeard = Math.max(macSeenAt ?? 0, island.startedAt);
  const silent = now - lastHeard >= MAC_SILENCE_MS;
  if (silent && !island.asleep) return "sleep";
  if (!silent && island.asleep) return "wake";
  return "none";
}

/** The channel update that shows the phone the Mac has gone quiet or come back. */
export function presenceStep(island: IslandState, macAsleep: boolean, timestamp: number): Step {
  return {
    kind: "channelUpdate",
    content: { ideas: island.ideas, signIns: island.signIns, macAsleep },
    timestamp,
  };
}

export type Delivery = "activity" | "alert";

export function deliveryOf(step: Step): Delivery {
  return step.kind === "alert" || step.kind === "badge" ? "alert" : "activity";
}
