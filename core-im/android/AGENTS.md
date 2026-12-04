# AGENTS.md — `:core-im`

Read `CLAUDE.md` here first. Repo-wide commands/conventions are in the root
`AGENTS.md`.

## Non-negotiable

- Only `:core-common` and `:core-im-crypto` as project dependencies.
- No vendor type in a public signature (`javap` snapshots are bytecode-level).
- Public models stay `class` + `Builder`.
- `DSK` never persisted; `send()` never reported as "delivered".

## Commands

```bash
./gradlew :core-im:test
./gradlew :core-im:apiCheck
./gradlew :core-im:apiDump     # only for an intentional additive change
```

## Where the behaviour is specified

- `docs/im-sdk-architecture.md` §4 (API, models, state machines, store),
  §5.3.1 (control-channel handshake), §6.7 (idempotency/ordering).
- `ImHandshake`'s KDoc lists the control-frame body keys; `:im-transport-*`
  implementations must not invent extra ones.
