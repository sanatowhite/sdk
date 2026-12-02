<!-- 由 CLAUDE.md 迁移生成（2026-11-04）。OpenCode v2 只加载 AGENTS.md，不读 CLAUDE.md。
     CLAUDE.md 原文件仍在，供 Claude Code 使用；后续修改请两处同步，或只改本文件并停止使用 Claude Code。 -->

# CLAUDE.md — `:downloadkit`

Directory-scoped guidance for Claude Code when working inside this module.
Only things specific to this module — JDK version, spotless, the four gate
commands live in the root `CLAUDE.md`.

## What this module is, and its boundary

Resumable download engine: HTTP Range resume, a bounded-concurrency task
queue, on-disk checkpointing (survives process death), and an optional
foreground-service + notification layer. Two entry points: `Downloader.getInstance(context)`
(process-wide singleton, the only one `DownloadService` can resolve) and the public
`Downloader(context, config, …)` constructor (an independent instance — own queue,
own task store, own scope; give it its own `downloadDir`). See `README.md`'s
"这是什么/不是什么" and "多个 `Downloader` 实例" for the full boundary.

## Dependency direction — the one thing narrower than `verifyModuleGraph`'s rule

This is the **first** `*kit` module (`:updatechecker`/`:backupkit`/`:logkit`
are the others) that is *not* zero-internal-dependency — it depends on
`:core-net` for OkHttp. That's a deliberate, reviewed exception
(`docs/adr/0013-downloadkit-depends-on-core-net.md`), not a precedent to
casually extend. If you're tempted to add a second dependency here, re-read
ADR 0013's reasoning first — the bar for "why does a `*kit` module need this"
is high on purpose.

## Concurrency model — read before touching `queue/DownloadQueue.kt`

Single-consumer-channel design, same discipline as `:core-net`'s
`ws.RealWebSocketConnection`: one `events: Channel<Event>` serializes every
command (`enqueue`/`pause`/`resume`/`cancel`) *and* every worker callback
(`Headers`/`Progress`/`Succeeded`/`AttemptFailed`/`GaveUp`) into a single loop
coroutine that owns `tasksById`/`activeWorkers`. Never add a second place that
mutates those maps — route through an `Event` instead, even if it feels like
overkill for a "trivial" change. `Entry.generation` exists to make stale
worker events (from a paused/canceled/superseded attempt) safely ignorable —
don't remove the generation check "because it looks redundant" without tracing
through what happens when a worker's terminal event arrives after a `pause()`
already tore it down.

## Testing quirks

- **`advanceUntilIdle()` does not reliably wake a `backgroundScope.launch { for (x in channel) {...} }` consumer in this repo's kotlinx-coroutines-test setup** — confirmed empirically, not documented upstream. Use `runCurrent()` after every `enqueue`/`pause`/`resume`/`cancel`/`trySend` in `DownloadQueue` tests instead (see `queue/DownloadQueueTest.kt`). For backoff-delay assertions, pair `advanceTimeBy(duration)` with `runCurrent()`.
- `DownloadQueue`/`OkHttpDownloadEngine` take an injectable `ioDispatcher: CoroutineDispatcher = Dispatchers.IO` specifically so tests can pass `StandardTestDispatcher(testScheduler)` — blocking file I/O (`TaskStore.save`, checksum verification, the final file copy) otherwise silently escapes onto a real thread pool that the virtual scheduler can't see or wait for.
- `Downloader.getInstance(...)` is a real process-wide singleton (`companion.instance`). Robolectric only spins up a fresh classloader when `@Config` actually differs between test methods in the same class — otherwise the singleton persists across methods. Any test calling `Downloader.getInstance(...)` must call `Downloader.resetForTesting()` in `@After`, or a later test silently inherits an earlier test's `Downloader` pointed at an already-deleted `TemporaryFolder` directory. The public `Downloader(context, config, …)` constructor is *not* the singleton — tests that need isolation and no shared state should prefer it (each instance owns its queue, so there is nothing to reset).
- `AndroidDownloadNotifier`/`DownloadService` tests need `testOptions.unitTests.isIncludeAndroidResources = true` (already set in `build.gradle.kts`) — they read real string resources under Robolectric.

## On-disk trust boundary — read before touching `store/`

`downloadDir` is the module's own working area; **the files inside it are untrusted
input on every launch**. Two invariants, both of which were missing and both of
which are load-bearing:

1. **`TaskStore.loadAll()` validates before it restores.** A sidecar is accepted only
   when `file.name == "<id>.meta"`, `id == taskIdFor(url, fileName)`, `fileName`
   passes `store/FileNamePolicy.kt`, and `destDir` is inside `downloadDir`. It then
   downgrades every `QUEUED` to `PAUSED`. Reason: on API 24–28 anything with
   `WRITE_EXTERNAL_STORAGE` can write into an external download directory, so a
   planted `evil.meta` used to make the next launch fetch attacker content into
   `/data/user/0/<pkg>/files/databases/app.db` with no user interaction. `QUEUED`
   is an in-memory phase — never let it survive a restart, or the downgrade above
   is all that stands between "planted file" and "executed task".
2. **Credential headers never reach external storage.** `DownloadConfig.default`
   uses `filesDir` (not `getExternalFilesDir`), and when
   `DownloadConfig.isOnExternalStorage` is true `TaskStore.save` strips
   `Authorization`/`Cookie`/`Proxy-Authorization`/`Set-Cookie` and marks the sidecar
   `credentialsStripped`, which `DownloadQueue` turns into
   `Failed(CredentialsUnavailable)` on restore — **not** a retry loop of `401`s.
   The documented recovery is `enqueue` with fresh headers, which is why
   `handleEnqueue` replaces (rather than idempotently skips) such an entry.

Two more things the same rule covers:

- **`fileName` is a file name, not a path.** `DownloadRequest.init` throws on
  separators/`.`/`..`/control characters/blank/too long, and `FileNamePolicy` runs
  again in `TaskStore.destinationFile` and in `loadAll`. It is a module-local copy
  on purpose: `:downloadkit`'s only internal dependency is `:core-net` (ADR 0013),
  and a dependency on `:core-files` for ~20 pure-function lines would be paid by
  every consumer of a download library.
- **The final publish is one `rename`, never `copyTo(overwrite = true)`.**
  `TaskStore.publish` renames same-directory (POSIX atomic) or writes a temp file
  in the destination directory first. `File.copyTo(overwrite = true)` deletes the
  target before streaming, so a crash or a full disk used to leave a truncated file
  *and* destroy the good copy that was there.

## The one command after touching this module


```bash
./gradlew :downloadkit:test :downloadkit:apiCheck :downloadkit:lintDebug
```

If you touched `engine/OkHttpDownloadEngine.kt`, also run the Range-resume
suite in isolation — it's the highest-value test in this module:

```bash
./gradlew :downloadkit:testDebugUnitTest --tests "*.engine.OkHttpDownloadEngineTest"
```
