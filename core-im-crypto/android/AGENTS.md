# AGENTS.md — `:core-im-crypto`

Rules for AI agents working in this directory. Read `CLAUDE.md` here first; the
repo-wide commands and conventions are in the root `AGENTS.md`.

## Non-negotiable

- `dependencies {}` in `build.gradle.kts` stays empty except `testImplementation`.
- No `android.*`, no reflection, no new crypto primitives.
- The public API only exposes `ByteArray` and this module's own types.
- `../fixtures/*.json` are read by three platforms; regenerating them is a spec
  change, never a side effect. Do not "fix" a red fixture test by editing the
  fixture.

## Commands

```bash
./gradlew :core-im-crypto:test
./gradlew :core-im-crypto:apiCheck
./gradlew :core-im-crypto:apiDump        # only after an intentional additive change
```

## Where to look before changing behaviour

- `docs/im-sdk-architecture.md` §5.3–§5.5 (handshake, envelope, AAD) and §5.10
  (golden vectors).
- `Ime1Lp` is the only length-prefix encoder — do not hand-roll offsets in a new
  class; add a helper there so the format stays in one place.
- `Ime1Codec.open` deliberately validates the header *before* decrypting and
  rebuilds AAD from caller-supplied routing fields. Do not "simplify" it to trust
  the header's own copy of those fields.
