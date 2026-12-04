# CLAUDE.md — `:core-im`

Directory-scoped guidance. Repo-wide rules live in the root `CLAUDE.md`.

## Dependency direction

`:core-im` is Tier 1 and depends on exactly two things: `:core-common`
(`AppResult`, `Flow` are in public signatures → `api`) and `:core-im-crypto`
(the default `IME1` sealer/handshake primitives). `verifyModuleGraph` enforces
this; do not add a third edge.

**Never import a transport here.** No `okhttp3.*`, no `com.google.firebase.*`, no
`io.sanato.appkit.im.transport.*`. The whole point is that swapping the carrier
does not touch the engine, the crypto or the UI.

## Rules that are decisions, not style

1. `send()` returning `Success` means **queued**, not delivered. UI must observe
   the store/`events`; painting "delivered" from the return value is a product bug.
2. `clientMessageId` is never regenerated on retry.
3. `messageSeq` (per-message) and `syncSeq` (event stream) are different; only a
   **contiguous** sync watermark may be acked. A hole must stop the ack, because
   acking past it lets the server GC the missing event permanently.
4. Inbound bodies go transport → decrypt → store. `events` is transient-only, so a
   slow UI cannot drop a message. Do not route messages through `SharedFlow`.
5. Local cache encryption uses `LSK` (host-owned, Keystore/Keychain). `DSK` is
   memory-only and must never touch disk.
6. Public models are plain `class` + `Builder` (ADR 0018). Adding a field is an
   additive property + setter; never a constructor parameter.
7. `ImError` is its own hierarchy. `toAppError()` lives in `:im-hilt` because
   `AppError` belongs to `:core-net` and Tier 1 may not depend on it.

## Test bar

`./gradlew :core-im:test :core-im:apiCheck`. The suite must keep covering: send →
`Sent`, retryable failure → backoff with the same cmid, fatal failure → `Failed`
and no auto-retry, duplicate `syncSeq` stored once, gap stored but not acked,
own-echo/foreign-`to_did` ignored, over-cap text rejected, history paging.
