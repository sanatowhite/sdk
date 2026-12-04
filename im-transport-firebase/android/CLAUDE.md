# CLAUDE.md — `:im-transport-firebase`

Directory-scoped guidance. Repo-wide rules live in the root `CLAUDE.md`.

## What must stay true

1. **No Firebase SDK on the classpath.** The v1 driver is REST + SSE over
   `:core-net`'s OkHttp. This is what keeps iOS at zero third-party dependencies
   (ADR 0017) and keeps `com.google.firebase.*` out of the POM. Do not add
   `firebase-database`/`firebase-firestore` "for convenience".
2. **`RtdbRestDriver`'s public constructor takes only our own types.** OkHttp is
   constructed internally. A host that needs custom networking supplies its own
   `FirebaseRelayDriver` implementation.
3. **Paths are the contract**, not implementation detail — `/c2s/{uid}/{cmid}`,
   `/s2c/{uid}/{deviceId}/{syncSeq}`, `/cursors/{uid}/{deviceId}`,
   `/handshake_req|res/{uid}/{nonce}`. The `cmid` in the path *is* the idempotency
   key (a retry overwrites the same node).
4. **The service account never appears here.** Only a per-user ID token via
   `FirebaseIdTokenProvider`. That is the whole security story of this transport.
5. **`ack()` only moves forward** and the RTDB rules must keep enforcing
   `newData.val() >= data.val()`. Without it a compromised device pushes the cursor
   into the future and makes the server GC unread `s2c` (self-DoS).
6. **`rtdb-rules.json` is code.** Run it through the Firebase Emulator Suite
   (`@firebase/rules-unit-testing`) when it changes — cross-uid read/write
   rejection, oversized `sealed`, duplicate `cmid`, cursor monotonicity.

## Geography

Firebase is **not** officially available in mainland China. Do not silently use
this transport for domestic users; the README says so and the architecture doc
(§7.6.5) treats it as a hard constraint, not a preference.
