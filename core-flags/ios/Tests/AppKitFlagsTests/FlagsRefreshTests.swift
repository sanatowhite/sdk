import AppKitCommon
import AppKitFlags
import XCTest

/// Refreshing: what a success changes, what a failure must **not** change, and how the throttle
/// behaves when the device clock moves backwards.
final class FlagsRefreshTests: XCTestCase {
    // MARK: - Success

    /// A successful refresh flips the effective map, reports `.remote`, stamps the clock and hands
    /// the whole snapshot to the cache in one `write(_:)`.
    func testSuccessfulRefreshWritesCacheAndFlipsEffectiveMap() async {
        let clock = TestClock(1_000)
        let cache = RecordingFlagCache(["greeting": .string("cache")])
        let source = ScriptedFlagSource(remote: [
            "greeting": .string("remote"),
            "max_retries": .int(9),
        ])
        let flags = Flags(source: source, cache: cache, now: { clock.current })

        await flags.loadCache()
        XCTAssertEqual(flags.value(TestFlags.greeting), "cache")

        guard case let .success(outcome) = await flags.refresh() else {
            return XCTFail("a healthy source must refresh")
        }
        XCTAssertTrue(outcome.updated)
        XCTAssertEqual(outcome.layer, .remote)
        XCTAssertEqual(outcome.fetchedAtMillis, 1_000)
        XCTAssertEqual(flags.value(TestFlags.greeting), "remote")
        XCTAssertEqual(flags.value(TestFlags.maxRetries), 9)

        XCTAssertEqual(cache.snapshot, ["greeting": .string("remote"), "max_retries": .int(9)])
        XCTAssertEqual(cache.allWrites, [["greeting": .string("remote"), "max_retries": .int(9)]])
    }

    /// A refresh that fetches an identical snapshot reports `updated == false` — callers must be
    /// able to use that to skip a re-render.
    func testIdenticalRefreshReportsNotUpdated() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["greeting": .string("remote")]),
            now: { 0 }
        )
        _ = await flags.refresh()
        guard case let .success(outcome) = await flags.refresh() else {
            return XCTFail("expected a successful refresh")
        }
        XCTAssertFalse(outcome.updated)
        XCTAssertEqual(outcome.layer, .remote)
    }

    // MARK: - Failure

    /// **The invariant this module is built around:** a failed refresh keeps the previous map.
    ///
    /// Comparing the *whole* map (via `observe()`'s first element) is the point — checking one flag
    /// would pass even if every other flag were blanked.
    func testFailedRefreshKeepsPreviousMap() async {
        let remote: [String: FlagValue] = [
            "greeting": .string("remote"),
            "max_retries": .int(9),
            "debug_banner": .bool(true),
        ]
        let source = ScriptedFlagSource([
            .success(remote),
            .failure(FlagsTestError.offline),
        ])
        let cache = RecordingFlagCache()
        let flags = Flags(source: source, cache: cache, now: { 0 })

        _ = await flags.refresh()
        let before = await firstElement(of: flags.observe())
        XCTAssertEqual(before, remote)

        let failure = await flags.refresh()
        XCTAssertEqual(failure.error as? FlagsTestError, .offline)

        let after = await firstElement(of: flags.observe())
        XCTAssertEqual(after, before, "a failed refresh must never blank or partially clear the flags")
        XCTAssertEqual(flags.value(TestFlags.greeting), "remote")
        XCTAssertEqual(flags.value(TestFlags.maxRetries), 9)
        XCTAssertEqual(flags.value(TestFlags.debugBanner), true)

        // The cache was written exactly once — by the success, never by the failure.
        XCTAssertEqual(cache.allWrites.count, 1)
        XCTAssertEqual(cache.snapshot, remote)
    }

    /// A source that fails on the **first** call: `.failure` is returned and the cache layer is what
    /// the app sees (no `fetchedAt` was ever recorded).
    func testFailingSourceBehavesLikeFailure() async {
        let flags = Flags(
            source: ScriptedFlagSource(.failure(FlagsTestError.offline)),
            cache: RecordingFlagCache(["greeting": .string("cache")]),
            now: { 5_000 }
        )
        await flags.loadCache()

        let outcome = await flags.refresh()
        XCTAssertEqual(outcome.error as? FlagsTestError, .offline)
        XCTAssertEqual(flags.value(TestFlags.greeting), "cache")

        // The failure did not stamp a fetch time, so the next stale check still has to go out.
        let stale = await flags.refreshIfStale()
        XCTAssertNotNil(stale.error)
    }

    // MARK: - Throttle

    /// Inside the window `refreshIfStale()` is a no-op (`updated == false`, no fetch); at the window
    /// boundary it refreshes.
    func testRefreshIfStaleThrottlesInsideWindowAndRefreshesAfter() async {
        let clock = TestClock(1_000_000)
        let source = ScriptedFlagSource(remote: ["greeting": .string("remote")])
        let flags = Flags(
            source: source,
            config: FlagsConfig(minimumRefreshIntervalMillis: 60_000),
            now: { clock.current }
        )

        guard case let .success(first) = await flags.refreshIfStale() else {
            return XCTFail("the first stale check must fetch")
        }
        XCTAssertEqual(first.fetchedAtMillis, 1_000_000)
        XCTAssertEqual(source.calls, 1)

        clock.advance(59_000)
        guard case let .success(throttled) = await flags.refreshIfStale() else {
            return XCTFail("a throttled stale check is a success, not an error")
        }
        XCTAssertFalse(throttled.updated)
        XCTAssertEqual(throttled.layer, .remote)
        XCTAssertEqual(throttled.fetchedAtMillis, 1_000_000, "a throttle must not advance the stamp")
        XCTAssertEqual(source.calls, 1, "inside the window nothing may be fetched")

        clock.advance(1_000) // exactly at the boundary: the window has elapsed
        guard case let .success(refreshed) = await flags.refreshIfStale() else {
            return XCTFail("the window elapsed; this must fetch")
        }
        XCTAssertEqual(refreshed.fetchedAtMillis, 1_060_000)
        XCTAssertEqual(source.calls, 2)
    }

    /// `refreshIfStale()` loads the cache as its first step, so a host that only ever calls the
    /// stale entry point still sees cached values even when the fetch fails.
    func testRefreshIfStaleLoadsTheCacheBeforeFetching() async {
        let flags = Flags(
            source: ScriptedFlagSource(.failure(FlagsTestError.offline)),
            cache: RecordingFlagCache(["greeting": .string("cache")]),
            config: FlagsConfig(minimumRefreshIntervalMillis: 60_000),
            now: { 1_000_000 }
        )
        XCTAssertEqual(flags.value(TestFlags.greeting), "default", "nothing is loaded before the first await")

        let first = await flags.refreshIfStale()
        XCTAssertNotNil(first.error)
        XCTAssertEqual(flags.value(TestFlags.greeting), "cache")

        // Nothing was ever fetched, so the window never started: the second call tries again.
        let second = await flags.refreshIfStale()
        XCTAssertNotNil(second.error)
    }

    /// **A backwards clock jump must not lock refreshing out.** With a naive
    /// `now - fetchedAt < window` test, a device clock that moves back a minute would refuse to
    /// refresh for that minute (or, on a badly wrong clock, for days).
    func testBackwardsClockJumpStillRefreshes() async {
        let clock = TestClock(1_000_000)
        let source = ScriptedFlagSource(remote: ["greeting": .string("remote")])
        let flags = Flags(
            source: source,
            config: FlagsConfig(minimumRefreshIntervalMillis: 60_000),
            now: { clock.current }
        )

        _ = await flags.refreshIfStale()
        XCTAssertEqual(source.calls, 1)

        clock.set(500) // the clock jumped 999_500 ms into the past
        guard case let .success(outcome) = await flags.refreshIfStale() else {
            return XCTFail("a backwards clock jump must still allow a refresh")
        }
        XCTAssertEqual(source.calls, 2)
        XCTAssertEqual(outcome.fetchedAtMillis, 500)
    }

    /// A window of `0` means "no throttle": every stale check fetches.
    func testZeroWindowNeverThrottles() async {
        let source = ScriptedFlagSource(remote: ["greeting": .string("remote")])
        let flags = Flags(
            source: source,
            config: FlagsConfig(minimumRefreshIntervalMillis: 0),
            now: { 1_000 }
        )
        _ = await flags.refreshIfStale()
        _ = await flags.refreshIfStale()
        XCTAssertEqual(source.calls, 2)
    }

    // MARK: - Concurrency

    /// Overlapping refreshes are **single-flight**: eight concurrent callers produce one fetch and
    /// one whole-map cache write, never an interleaved partial one.
    func testConcurrentRefreshesAreSingleFlightAndWriteWholeMaps() async {
        let payload: [String: FlagValue] = [
            "greeting": .string("remote"),
            "max_retries": .int(9),
            "debug_banner": .bool(true),
        ]
        let source = ScriptedFlagSource(remote: payload)
        source.delayNanos = 50_000_000 // 50 ms: far longer than it takes 8 tasks to start
        let cache = RecordingFlagCache()
        let flags = Flags(source: source, cache: cache, now: { 1_000 })

        let outcomes = await withTaskGroup(of: AppResult<RefreshOutcome>.self) { group in
            for _ in 0..<8 {
                group.addTask { await flags.refresh() }
            }
            var results: [AppResult<RefreshOutcome>] = []
            for await result in group { results.append(result) }
            return results
        }

        XCTAssertEqual(outcomes.count, 8)
        XCTAssertTrue(outcomes.allSatisfy(\.isSuccess))
        XCTAssertEqual(source.calls, 1, "overlapping refreshes must coalesce into one fetch")

        // No partial map was ever written: every write is the complete payload.
        XCTAssertEqual(cache.allWrites, [payload])
        XCTAssertEqual(cache.snapshot, payload)

        XCTAssertEqual(flags.value(TestFlags.greeting), "remote")
        XCTAssertEqual(flags.value(TestFlags.maxRetries), 9)
        XCTAssertEqual(flags.value(TestFlags.debugBanner), true)
    }

    /// A refresh started **after** the shared one finished is not swallowed by it: the single-flight
    /// slot is cleared by its owner.
    func testRefreshAfterCompletionFetchesAgain() async {
        let source = ScriptedFlagSource([
            .success(["greeting": .string("first")]),
            .success(["greeting": .string("second")]),
        ])
        let flags = Flags(source: source, now: { 0 })

        _ = await flags.refresh()
        XCTAssertEqual(flags.value(TestFlags.greeting), "first")

        _ = await flags.refresh()
        XCTAssertEqual(flags.value(TestFlags.greeting), "second")
        XCTAssertEqual(source.calls, 2)
    }

    /// Concurrent reads while a refresh is in flight see either the old or the new snapshot — never
    /// an empty in-between.
    func testConcurrentReadsDuringRefreshSeeWholeSnapshots() async {
        let payload: [String: FlagValue] = ["greeting": .string("remote")]
        let source = ScriptedFlagSource([
            .success(["greeting": .string("cache")]),
            .success(payload),
        ])
        source.delayNanos = 20_000_000
        let flags = Flags(source: source, cache: RecordingFlagCache(["greeting": .string("cache")]), now: { 0 })
        await flags.loadCache()
        _ = await flags.refresh()

        let seen = await withTaskGroup(of: String.self) { group in
            group.addTask {
                _ = await flags.refresh()
                return ""
            }
            for _ in 0..<20 {
                group.addTask { flags.value(TestFlags.greeting) }
            }
            var values: [String] = []
            for await value in group where !value.isEmpty { values.append(value) }
            return values
        }

        XCTAssertFalse(seen.isEmpty)
        XCTAssertTrue(
            seen.allSatisfy { $0 == "cache" || $0 == "remote" },
            "a reader must only ever see a whole snapshot, never a blanked or partial map: \(Set(seen))"
        )
        XCTAssertEqual(flags.value(TestFlags.greeting), "remote")
    }
}
