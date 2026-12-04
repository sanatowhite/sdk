# AGENTS.md — `:feature-im`

Read `CLAUDE.md` here first; repo-wide rules are in the root `AGENTS.md`.

## Non-negotiable

- Screen stays stateless; `hiltViewModel()` only in the `*Route` composables.
- Delivery state comes from `ImMessage.status` — never paint `send()` success as
  "delivered".
- `retry()` reuses the outbox row's `clientMessageId`; never mint a new one.
- Capability gating uses `ImCapabilities` only — no provider-name branching.
- No message text, title or user input in route arguments, logs or telemetry.
- Dependency set is `:core-im` / `:core-common` / `:core-ui` (api) +
  `:im-hilt` (implementation). Do not add a transport or `:core-auth`.

## Commands

```bash
./gradlew :feature-im:test
./gradlew :feature-im:assembleDebug
```

## Where the behaviour is specified

`docs/im-sdk-architecture.md` §4.3 (capability matrix gates the UI), §4.6
(transient events vs store), §8.1 (`send` != delivered);
`docs/im-usage-android.md` §6–§8 (host wiring and error handling).
