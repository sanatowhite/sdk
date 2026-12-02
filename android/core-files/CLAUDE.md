# CLAUDE.md — `:core-files`

Directory-scoped guidance for Claude Code when working inside this module. Only
things specific to this module — JDK version, spotless, the gate commands live
in the root `CLAUDE.md`.

## What this module is, and where the boundary sits

Three layers over one directory: `FileStore` (key → bytes), `ObjectStore<T>`
(versioned JSON envelope on top of it), `DirectoryMigrator` (one-shot,
retryable directory migrations recorded in `.version`). Tier 1: `javax.inject`
annotations are available but this module injects nothing, there is no Hilt
binding, and `Context` must never appear — a `java.io.File` is the only input, so
the same code runs in a plain JVM unit test, a JVM tool and an app.

Not here on purpose: encryption (`:logkit`), an in-memory cache, a database.
If you are about to add a caching layer, re-read "Known limitations" in
`README.md` — the atomic-rename guarantee is what makes caching unnecessary for
correctness, and a cache would need an invalidation story this module has none of.

## Atomic write — the invariant everything else is arranged around

`FileStore.write` creates its temporary file **in the destination's own
directory** (`File.createTempFile(prefix, temporarySuffix, parent)`), optionally
`fd.sync()`s it, then `File.renameTo`s it over the destination.

- Do **not** replace this with delete-then-rename, `FileOutputStream(destination)`
  directly, or a temp file in `cacheDir`: the first two open a window where the
  destination does not exist or is truncated, the third makes the rename
  cross-filesystem (not atomic) on some devices.
- Do **not** reach for `java.nio.file.Files.move(..., ATOMIC_MOVE)`. `minSdk = 24`
  and this module deliberately does not enable core-library desugaring, so
  `java.nio.file` is unavailable at runtime (API 26+). `File.renameTo` is
  `rename(2)` on Android/Linux and *replaces* an existing target — that
  replacement is the overwrite semantic, not an accident.
- The parent directory is never fsynced, so "the rename itself is durable" is not
  promised. Say that out loud rather than implying stronger guarantees; a real
  directory fsync needs `open(dir)` which `java.io` cannot do portably.
- Any failure deletes the temporary file and rethrows, which is the whole reason
  a failed write leaves the previous value readable. If you add a new failure
  path inside `writeBlocking`, keep it inside the `try` that owns that cleanup.

## `KeyPolicy` is the only traversal gate

`File(root, key)` is only safe because `KeyPolicy.invalidReason` rejected
absolute prefixes, `.`/`..` segments and backslashes first. Every entry point in
`FileStore` (`write`/`read`/`delete`/`move`) funnels through `resolve(key)`, and
`exists()` through `resolveOrNull`. Do not add a second, weaker check (no
`canonicalPath.startsWith` "defence in depth") — two rules drift, and the tests
in `KeyPolicyTest`/`FileStoreTest` pin *this* one. `ObjectStore` deliberately
validates nothing itself; it inherits `FileStore`'s gate.

`MAX_SEGMENT_BYTES` exists next to the character limit because the filesystem
limit is on UTF-8 **bytes**: a 100-character CJK segment is 300 bytes, passes a
character-only check, and then fails at the OS boundary with `ENAMETOOLONG`
(a `FileStoreError.Io` no host can act on). Keep both checks.

## Public API snapshot gotchas (this repo's `sanato.api.check` is `javap -public` based)

- A `const val` inside a companion object compiles to a **public static field**,
  even when the companion itself is `private`. `FileStore`'s temp-prefix numbers
  are locals for exactly that reason.
- A top-level `typealias` (`ObjectMigration`) generates an empty
  `ObjectStoreKt` facade class, which shows up in `api/core-files.api` as a
  public class with no members. Harmless; don't "clean it up" by deleting the
  typealias.
- `kotlinx-serialization-json` is `api()` in `build.gradle.kts`, not
  `implementation()`: `Json` and `KSerializer` are in `ObjectStore`'s public
  constructor. Demoting it back breaks every consumer at compile time.

## Test quirks

- Tests are plain JVM JUnit4 + `runTest`; no Robolectric. `Dispatchers.IO` is
  real there, so the atomic-write race test
  (`a reader never observes a partially written value`) genuinely races a writer
  and a reader instead of being serialised by a virtual scheduler — keep it that
  way, it is the only test that would catch a non-atomic write.
- Filesystem-level write failure is injected by `chmod`-ing a subdirectory read-only
  plus an `Assume` guard (`FileStoreTest`), not by a production seam. Do not add a
  `protected open fun rename(...)`-style hook to `FileStore` just to make that
  test easier — it would become public API. As root the test skips by design.
- `TemporaryFolder` roots are nested one level (`tempFolder/store`) so `..`
  traversal cases have a real target to escape into and can assert it was not
  created.
- Test-only helpers live in `TestAssertions.kt`: `valueOrFail()`/`errorOrFail()`
  turn an `AppResult` into the value or the typed `FileStoreError`, so a broken
  invariant reports *which* error surfaced instead of a bare cast failure.

## The commands after touching this module

```bash
./gradlew :core-files:testDebugUnitTest :core-files:apiCheck :core-files:lintDebug
```

39 tests today (FileStore 14, DirectoryMigrator 10, ObjectStore 9, KeyPolicy 6).
If you touched `FileStore.kt`, also run the race test alone — it is the highest-value
test here:

```bash
./gradlew :core-files:testDebugUnitTest --tests "*FileStoreTest*partially written*"
```

`spotless` is applied only on the root project, so `:core-files:spotlessCheck`
does not exist; use the IDE hook to format a single file without touching other
sessions' in-progress files in a shared working tree:

```bash
./gradlew spotlessApply -PspotlessIdeHook=$PWD/core-files/src/main/kotlin/io/sanato/appkit/core/files/FileStore.kt
```
