# CLAUDE.md — `:im-transport-slack`

Directory-scoped guidance for agents working inside this module. Repo-wide rules
(JDK 17, spotless, the gate commands) live in the root `CLAUDE.md`.

## What this module is, and the one thing it must never do

Slack used as a **transport**: `chat.postMessage` up, `conversations.history`
polling down, plus a dedicated control channel for enrollment/handshake. Every
payload is an `IME1` envelope; Slack only ever sees base64.

**Never send plaintext, a display name, an attachment name or a token into a Slack
message.** The channel is a wire, not a UI. The single exception is control frames
(`im.control.v1`), which are plaintext *by design* and contain only public keys,
nonces and signatures — they never carry a message body or a user-visible string
other than ids.

## Legal / distribution red line (read before touching credentials)

`SlackCredentials.BotToken` means the `xoxb-` is inside the APK and can be
extracted by decompilation. That is acceptable **only** for one person's private
workspace. It must never ship to end users:

- the token comes from `local.properties` (git-ignored) into a `debug`/`personal`
  build variant only;
- the release build must be structurally unable to contain a non-empty `xoxb-`
  (see `tools/bootstrap.sh`'s fork checklist — same gate family as
  `-PrequireRecipientKeyRotation`);
- if a public distribution is needed, use `:im-transport-firebase` or a relay.

## Slack facts that broke previous revisions — do not "clean up"

1. **`chat.postMessage` ignores `client_msg_id`.** Idempotency is
   `metadata.event_payload.cmid` + a history re-check by the server. Do not
   re-introduce `client_msg_id` and assume it works.
2. **`conversations.history` returns `metadata` only with
   `include_all_metadata=true`.** Removing that query parameter silently breaks
   idempotency (the field just disappears).
3. **`bot_id` filtering is forbidden here.** In this pipeline the app and the
   server share the same bot, so filtering by `bot_id == self` makes both sides
   dead-lock into ignoring each other. Filter by the envelope's `dir` and
   `to_did` instead.
4. **`ts` is a string.** `SlackTransport` compares it via `asSlackTs()`
   (integer part, then the fraction as a fixed-width string). Never parse it as a
   `Double` — two messages in the same second can collide.
5. **Keep the polling interval at >= 5 s in production** (`SlackTransportConfig.Builder`
   hard-rejects `pollIntervalMillis < 1_000` and defaults to 5_000; the 1 s floor exists
   only so tests can advance virtual time). Slack tightened
   `conversations.history` for non-Marketplace apps; polling at 2 s gets the whole
   workspace 429'd. When someone asks for lower latency, the answer is the
   Firebase transport or Socket Mode, not a smaller interval.
6. **3,500-char ceiling** for one `chat.postMessage` text. The envelope JSON must
   fit; larger content belongs in `IMA1` file upload (Phase 3), never a split
   envelope.

## Test bar

`./gradlew :im-transport-slack:test` covers: envelope-only payload, `s2c` send
rejection, text cap, poll filtering (own / foreign / human / `c2s`), control
nonce correlation and timeout, `ts` comparison, token redaction. When adding a
caller, add a fixture for the Slack JSON shape you depend on — especially
`metadata.event_payload`.
