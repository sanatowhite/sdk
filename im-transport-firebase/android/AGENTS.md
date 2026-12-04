# AGENTS.md — `:im-transport-firebase`

Read `CLAUDE.md` here first; repo-wide rules are in the root `AGENTS.md`.

## Non-negotiable

- No `com.google.firebase.*` dependency, no Firebase SDK types anywhere.
- Service account never leaves the server; only `FirebaseIdTokenProvider` here.
- Path layout is the server contract — change it only with a server change and a
  `docs/im-server-interaction.md` update.
- `rtdb-rules.json` changes require an Emulator-rules test in the same PR.

## Commands

```bash
./gradlew :im-transport-firebase:test
./gradlew :im-transport-firebase:apiCheck
```

## Where the behaviour is specified

`docs/im-sdk-architecture.md` §7.6 (paths, rules, cost/geo boundaries) and
`docs/im-server-interaction.md` §5 (Admin SDK listener, cursor GC, error mapping).
