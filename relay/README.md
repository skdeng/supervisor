# Companion relay

A mailbox between SuperVisor on the Mac and its iPhone companion, and the sender of the
companion's push notifications. It runs on Cloud Run, scaled to zero, with Firestore for
storage.

The relay is not trusted with content. Everything the two devices say to each other is a
sealed frame (`Packages/CompanionLink`) that the relay stores and hands over as opaque bytes.
What it does see: which pairing a request belongs to, sizes and times, and the two integers of
a Live Activity (ideas waiting, sign-ins needed), which Apple's push service carries in the
clear in any case.

## Who may call what

| Caller | Proof | May call |
|---|---|---|
| The Mac's owner | `Authorization: Bearer <ADMIN_TOKEN>` | `POST /v1/pairings` |
| A phone that scanned the pairing code | `Authorization: Bearer <enrollment token, base64url>`; the pairing stores the token's SHA-256 | `POST /v1/pairings/{id}/enroll`, once, before the offer expires |
| The Mac | Signed request, role `mac` | the `mac` rows below |
| The phone | Signed request, role `phone` | the `phone` rows below |
| The scheduler | `Authorization: Bearer <TICK_TOKEN>` | `POST /v1/tick` |

A signed request carries `X-SV-Role`, `X-SV-Time`, `X-SV-Nonce`, `X-SV-Signature`: an Ed25519
signature by the device's signing key over

```
SVR1\n<METHOD>\n<path with query, as sent>\n<hex SHA-256 of the body>\n<time>\n<nonce>\n<role>
```

`Packages/CompanionLink/Vectors/relay-request.json` holds one request with its signed bytes
and signature; the Swift package and this service each check their implementation against it.
A request is refused when its time is more than 300 seconds from the relay's clock, when its
nonce does not match `^[A-Za-z0-9_-]{16,64}$`, or when the pairing has already seen that role
and nonce within the last 11 minutes: longer than the 10 minutes a signed request can stay
inside the time window, so no request is accepted twice.

A time outside the window is answered 401 `clock_skew`, whatever else the request holds and
whether or not its pairing exists, so a device with a wrong clock can say so. Every other
failure to prove who is calling is 401 `unauthorized`, including a pairing the relay does not
hold.

## Endpoints

Bodies are JSON. Frames, keys, and the hello are standard base64 in JSON and raw bytes in
Firestore. `{id}` matches `^[A-Za-z0-9_-]{16,64}$`.

| Method and path | Caller | Request | Response |
|---|---|---|---|
| `POST /v1/pairings` | admin | `{pairing, macSigning, enrollmentHash, expires}` | 201; 409 `conflict` if the id exists |
| `POST /v1/pairings/{id}/enroll` | enrollment token | `{phoneSigning, hello}` | 204; 409 once enrolled; 410 `expired` |
| `GET /v1/pairings/{id}/hello` | mac | | 200 `{hello}`; 404 until a phone enrolls |
| `PUT /v1/pairings/{id}/welcome` | mac | `{welcome}` | 204; 409 unless the pairing is `enrolled` |
| `GET /v1/pairings/{id}/welcome` | phone | | 200 `{welcome}`; 404 until the Mac has sent it |
| `POST /v1/pairings/{id}/confirm` | mac | | 204; the pairing becomes `active`; 409 unless it is `enrolled` and holds a welcome |
| `DELETE /v1/pairings/{id}` | mac or phone | | 204; deletes everything the pairing holds, and its broadcast channel |
| `PUT /v1/pairings/{id}/snapshot` | mac | `{revision, frame}` | 200 `{stored, revision, phoneSeenAt}`; `stored` is false when the request's `revision` is not above the stored one, and the response's `revision` is the one the relay holds afterwards |
| `GET /v1/pairings/{id}/snapshot` | phone | | 200 `{revision, frame, macSeenAt}`; 404 when none; 403 `not_confirmed` before the Mac confirms |
| `POST /v1/pairings/{id}/decisions` | phone | `{id, frame}` | 204, also when that id is already queued; 429 `rate_limited` past 50 queued |
| `GET /v1/pairings/{id}/decisions` | mac | | 200 `{decisions: [{id, frame}], phoneSeenAt}`: the oldest 20, by when each arrived and then by id |
| `DELETE /v1/pairings/{id}/decisions/{decision}` | mac | | 204 |
| `PUT /v1/pairings/{id}/push` | phone | `{startToken, deviceToken, activitiesEnabled}`; a token is hex, or null to leave the stored one as it is | 204 |
| `POST /v1/pairings/{id}/island` | mac | `{command, ideas, signIns}`; `command` is `start`, `update`, or `end`; counts are integers 0 to 999 | 200 `{delivered}`: `activity`, `alert`, or `none` |
| `POST /v1/tick` | scheduler | | 204 |
| `GET /health` | anyone | | 200 |

Errors are `{"error": "<code>"}` with one of `bad_request`, `unauthorized`, `clock_skew`,
`not_found`, `conflict`, `too_large`, `expired`, `not_confirmed`, `rate_limited`,
`unavailable`. A response
never repeats anything the request carried.

Size limits: a snapshot frame is at most 716,800 bytes, a decision frame 8,192, a hello 2,048,
a welcome 256;
a request body is at most 1 MiB on the snapshot route and 16 KiB elsewhere.

`macSeenAt` and `phoneSeenAt` are milliseconds since 1970 by the relay's clock, or null. The
Mac's is refreshed by any signed request from the Mac, the phone's by `GET snapshot`.

## A pairing's life

`offered` (created by the Mac, with `expires` at most 15 minutes ahead) → `enrolled` (one
phone presented the token before `expires`)
→ `active` (the Mac's owner confirmed the code both screens show). Between enrolling and
confirmation the Mac leaves a welcome for the phone: a sealed value both devices need before
either can show the code. Until the pairing is active the phone can fetch that welcome, delete
the pairing, and nothing else. A pairing that is not active 15 minutes after it was created is
deleted by the next tick.

## The island

The Mac decides when the phone's Live Activity starts, changes, and ends; the relay turns each
command into pushes.

`start` needs a start token on file and Live Activities enabled; with either missing, a plain
alert goes out in the activity's place. `update` and `end` follow the activity itself: while
one is live they go to its broadcast channel, whatever has become of the start token since.

| Command | Activity path | Otherwise |
|---|---|---|
| `start` | With a start token and Live Activities enabled: push-to-start with the pairing's broadcast channel (created on first use) and a localized alert; `activity` | An alert with a badge of `ideas` to the device token; `alert`. With no device token, `none`. |
| `update` | While an activity is live: a channel update at priority 5; `activity` | A badge-only push; `alert` or `none` |
| `end` | While an activity is live: a channel end dismissed at once, and the badge cleared; `activity` | The badge cleared; `alert` or `none` |

- The activity's attributes type is `WaitingAttributes` and its content state is
  `{ideas, signIns, macAsleep}`, as `ios/Shared/WaitingAttributes.swift` declares them.
- Alerts name localized strings in the app's bundle and carry no arguments. A Live Activity
  push carries them as `"alert": {"title": {"loc-key": …}, "body": {"loc-key": …}}`, the form
  ActivityKit reads; a plain alert as `"alert": {"title-loc-key": …, "loc-key": …}`. These are
  the only alerts this relay sends. Whoever holds its push key could send others, which is
  why nothing the app or the activity renders is taken from a push.
- An activity counts as live for 8 hours from its start, which is when iOS ends it.
- Each push to a pairing's channel carries a `timestamp` above the last one sent there, since
  ActivityKit drops an update that is not newer than the one it shows.
- When the Mac has sent nothing for 5 minutes while an activity is live, the next tick sends a
  channel update with `macAsleep: true`. Once the Mac is heard from again, the next tick sends
  one with `false`, as does the Mac's next island command. No push to Apple is made inside a
  request other than `island` and `DELETE`.
- A request to Apple that gets no answer within 5 seconds is given up, and the connection it
  was on is not used again.

The provider token for Apple's push service is kept in Firestore with the time it was issued
and reused for 50 minutes: Apple refuses a token refreshed more than once in 20 minutes, and
an instance that starts cold would otherwise issue one each time.

## Configuration

| Variable | What |
|---|---|
| `ADMIN_TOKEN`, `TICK_TOKEN` | Bearer secrets, from Secret Manager |
| `APNS_KEY` | The `.p8` signing key's text, from Secret Manager |
| `APNS_KEY_ID`, `APNS_TEAM_ID` | The key's id and the team's |
| `APNS_BUNDLE_ID` | `com.supervisor.companion` |
| `APNS_ENV` | `sandbox` or `production`; it must match how the iPhone app was signed (a development build uses `sandbox`) |
| `APNS_BROADCAST_HOST` | Optional. The host for channel pushes when it differs from the one for device pushes. |

## Deployment

The service depends on four things outside its code:

- **Time-to-live policies** in Firestore on the `nonces` and `decisions` collection groups,
  both on the field `expireAt`. Without them every signed request leaves a document for good.
- **A Cloud Scheduler job** that calls `POST /v1/tick` every 5 minutes with the tick token.
  Without it unconfirmed pairings are never deleted (and four of them stop the Mac pairing
  again), a silent Mac is never marked asleep, and an expired activity is never noted.
- **A cap on instances** (`--max-instances`, a small number: one person's traffic needs one).
  Requests from strangers are refused before anything is written, but each still costs an
  instance's time, and the cap is what bounds that.
- **The secrets** in Secret Manager, mounted as the variables above.

## Development

```
npm install
npm test
```

Tests run against an in-memory store and a local HTTP/2 server standing in for Apple's.
