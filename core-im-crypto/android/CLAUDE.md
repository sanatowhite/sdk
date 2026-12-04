# CLAUDE.md — `:core-im-crypto`

Directory-scoped guidance. Repo-wide rules (JDK 17, spotless, gate commands) live
in the root `CLAUDE.md`.

## The one rule that overrides everything

**This module declares zero dependencies.** `dependencies {}` contains only
`testImplementation`. It is Tier 0 by construction: a consumer adds this AAR and
gets no AndroidX, no coroutines, no OkHttp, no Firebase. Adding one dependency
turns `:core-im-crypto` from "auditable leaf" into "another transitive graph" —
if you think you need one, the answer is to inline 30 lines or to change the
design (see `:logkit`'s hand-rolled HKDF for the precedent).

Corollary: **no `android.*` calls** and no reflection. Everything is
`javax.crypto` / `java.security`, which is why the unit tests run on a plain JVM
without Robolectric.

## Wire format is frozen

`IME1`'s byte layout, `AAD`, `AAD_wrap` and the three transcripts are a
cross-platform contract, not an implementation detail. Three test suites
(Android, iOS, server) read the committed `../fixtures/*.json`. If you change a
prefix, a field order or a length prefix:

1. the golden-vector test goes red — that is the mechanism working;
2. regenerate with `IM_REGENERATE_FIXTURES=true ./gradlew :core-im-crypto:testDebugUnitTest --tests '*Ime1FixtureGeneratorTest*'`;
3. review the diff and update the iOS/server fixtures in the same PR;
4. bump `formatVersion` if a *reader* can no longer parse old bytes. New algorithm
   ids do **not** need a bump.

## Do not hand-write cryptography

Allowed here: composing standard primitives into a fixed byte layout (that is the
whole module). Forbidden: ratchets, MLS, custom curve arithmetic, custom AEAD.
Also never put `SecretKey`/`Cipher`/`GCMParameterSpec`/`KeyStore` in a public
signature — an apiCheck snapshot is bytecode-level and a vendor type there is an
ABI leak.

## Test bar

`./gradlew :core-im-crypto:test :core-im-crypto:apiCheck` after any change. The
suite must keep covering: round-trip per content type, single-field AAD tamper,
direction swap, truncation at every boundary, unknown algorithm ids, compression
flag rejection, HKDF RFC 5869 vectors, DSK derivation fixture.
