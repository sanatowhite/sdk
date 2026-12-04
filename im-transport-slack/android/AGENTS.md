# AGENTS.md — `:im-transport-slack`

Read `CLAUDE.md` here first; repo-wide rules are in the root `AGENTS.md`.

## Non-negotiable

- `xoxb-` in the APK is **personal private workspace only**; never a release build,
  never a log line, never telemetry.
- `conversations.history` must pass `include_all_metadata=true`; without it Slack
  omits `metadata` and idempotency silently breaks.
- Never filter by `bot_id` in this pipeline — app and server share the bot.
- Do not lower `pollIntervalMillis` below 1 s (Builder rejects); production uses >= 5 s.

## Commands

```bash
./gradlew :im-transport-slack:test
./gradlew :im-transport-slack:apiCheck
```

## Where the behaviour is specified

`docs/im-sdk-architecture.md` §7.3.1 (transport scope/limits) and
`docs/im-server-interaction.md` §4 (Slack transport contract, control frames).
