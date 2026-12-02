# CLAUDE.md — `:core-flags`

Directory-scoped guidance for Claude Code when working inside this module.
Only things specific to this module — JDK version, spotless, the four gate
commands live in the root `AGENTS.md`.

## What this module is, and its boundary

The layer *under* remote config: `Flag<T>` declarations, a four-layer resolver
(local override → remote → cache → default), a `StateFlow` of the merged raw
values, and a diagnostics stream. `Flags` is the only entry point a consumer
touches; `FlagSource`/`FlagCache` are the two host-implemented halves. See
`README.md`'s "这是什么/不是什么" for the full boundary.

## Dependency direction

`verifyModuleGraph` maps it to `{ ":core-common" }` and that set is the point of
the module: this is a Tier-1 capability module, so it knows nothing about
`:core-files` (storage), `:core-net` (transport), or any vendor SDK. The
`:core-files` `ObjectStore` cache and the Firebase Remote Config source live in
`README.md` as host-side code, not here. If a change "needs" a second
dependency, the change is in the wrong module.

Public API is additive-only — `api/core-flags.api` is a javap snapshot, so it
also contains `internal` members (`Decoded`, `decode$core_flags`). Refactoring
those still needs `apiDump`, but is not a consumer-facing break (same caveat as
`:safemodekit`/`:backupkit`).

## The six invariants — every one of them is a test, don't "optimize" them away

1. **No coercion.** A `FlagValue.String("1")` for an `IntFlag` is *skipped*, not
   parsed. `FlagDiagnosticsTest.wrongTypeNeverThrowsAndIsNeverCoerced` is the
   guard; it fails if someone adds a lenient parse.
2. **No throwing.** `get()` always returns a `T`. `FlagSource` throwing is
   handled exactly like it returning `Failure`
   (`FlagsRefreshTest.aThrowingSourceIsTreatedExactlyLikeAFailedOne`).
3. **No blanking.** A failed refresh leaves the previous remote *and* cache
   layers untouched and does not rewrite the store
   (`FlagsRefreshTest.failedRefreshKeepsEveryValueExactlyAsItWas` runs against
   `NoFlagCache` on purpose — with a cache layer in play the cache rescues the
   value and the test would no longer tell "kept" from "blanked").
4. **No silent skips.** Every discarded layer value is recorded once per
   `(flag, layer)` in `diagnostics`, and the entry disappears when that layer
   decodes again.
5. **Single flight.** `refresh()` holds a `Mutex`; two refreshes never have
   fetches in flight at the same time
   (`FlagsRefreshTest.concurrentRefreshes…` asserts
   `FakeFlagSource.maxConcurrentFetches == 1` — that assertion, not the map
   comparison, is what breaks without the mutex).
6. **Immediate first emission.** `observe()` is backed by a `MutableStateFlow`
   constructed with `emptyMap()`, never `null`/`Nothing`, so a UI can collect it
   without a loading branch.

Every `catch` around host code (`cache.read`, `cache.write`, `source.fetch`)
rethrows `CancellationException` first. Dropping that turns a cancelled scope
into a swallowed cancellation.

## `cacheLayer` is deliberately asymmetric — don't "fix" it

The cache layer holds what the store returned **at the start of the latest
refresh**, not what that refresh wrote. That is what lets a malformed remote
value fall through to the last known-good value *in the same session*; if the
fresh snapshot also replaced the cache layer, the only copy that still decoded
would be gone. Consequence to keep in mind: after a successful fetch the
effective advice is "remote wins", and the store is only guaranteed to reflect
it on the next launch.

`loadCacheLayer()` also refuses to replace a non-empty layer with an empty read.
Without that, a store that momentarily reads blank would blank flags that the
failed fetch was supposed to leave alone
(`FlagsRefreshTest.aStoreThatSuddenlyReadsEmpty…`).

## `get()` has a side effect, and that is not a bug

Diagnostics are recorded inside `get()` because the id↔type pairing only exists
on the `Flag<T>` object — `refresh()` sees bare `FlagValue`s and cannot validate
anything. So `get()` mutates the diagnostics `StateFlow` (deduped, bounded to 32).
Don't move validation into `refresh()`; do keep `get()` cheap — the three
`resolve()` calls are written out one by one instead of looping over a list
built per call, precisely because a screen may read several flags per
composition.

## Testing quirks

- **JUnit4**, not JUnit5 (root `AGENTS.md` says otherwise for the repo's history;
  `sanato.android.library` injects JUnit4 + `kotlinx-coroutines-test` + turbine +
  mockk). Test method names are camelCase, like the rest of the repo, not
  backticked sentences.
- Test doubles live in `TestDoubles.kt`: `FakeFlagSource` (mutable answer, call
  count, `maxConcurrentFetches`), `RecordingFlagCache` (write log, `stored` is
  mutable, `persistWrites = false` models a store that keeps serving its old
  snapshot), `FakeClock`, plus `requireSuccess()`/`requireFailure()` unwrappers
  that fail the test with the real error instead of a cast exception.
- `RecordingFlagCache.write` suspends (`delay(1)`) on purpose: without a
  suspension point a concurrent-refresh test can never interleave anything.
- `runCurrent()` is needed after `backgroundScope.launch { observe().toList(...) }`
  before asserting the collector saw a change. For `advanceUntilIdle()` /
  `runCurrent()` the test class needs `@OptIn(ExperimentalCoroutinesApi::class)`.

## The one command after touching this module

```bash
./gradlew :core-flags:testDebugUnitTest :core-flags:apiCheck
```

`./gradlew :core-flags:apiDump` first if the public API intentionally changed,
and commit `core-flags/android/api/core-flags.api` with it.
