# AGENTS.md — `:im-hilt`

Read `CLAUDE.md` here first; repo-wide rules are in the root `AGENTS.md`.

## Non-negotiable

- No transport import, no OkHttp/Firebase import, no `:core-auth` dependency.
- `ImStore` stays overridable by the host; `ImModule` is the only place defaults live.
- Sign-out order: epoch → transport close → invalidate keys → clear store, under a Mutex.

## Commands

```bash
./gradlew :im-hilt:test :im-hilt:apiCheck
```

## Where the behaviour is specified

`docs/im-sdk-architecture.md` §9 (wiring, sign-out, push) and §10.1 (key landing
sites — `DSK` memory-only, `LSK` in Keystore/Keychain).
