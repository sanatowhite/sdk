# AGENTS.md — `:im-transport-feishu`

Read `CLAUDE.md` here first; repo-wide rules are in the root `AGENTS.md`.

## Non-negotiable

- `app_secret` in the APK is **personal private tenant only**; never a release build,
  never a log line, never telemetry.
- `GET /im/v1/messages` must pass `start_time` in **seconds** and dedupe by
  `message_id` — the bound is inclusive, so a seconds cursor alone re-delivers.
- Never filter by `sender_type`/`sender.id` in this pipeline — app and server share
  the same bot.
- `tenant_access_token` refresh happens **exactly once** per rejected call
  (401 / `99991663`); anything else fails closed.
- Do not lower `pollIntervalMillis` below 1 s (Builder rejects); production uses >= 5 s.

## Commands

```bash
./gradlew :im-transport-feishu:test
./gradlew :im-transport-feishu:apiCheck
```

## Where the behaviour is specified

`docs/im-sdk-architecture.md` §7.5 (Feishu scope/limits) and
`docs/im-server-interaction.md` §4 (control-channel contract, shared by every transport).
