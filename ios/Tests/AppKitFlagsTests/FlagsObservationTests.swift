import AppKitCommon
import AppKitFlags
import XCTest

/// `observe()`: the first element arrives on subscription, and later elements arrive exactly when
/// the effective map changes.
final class FlagsObservationTests: XCTestCase {
    /// The current map is delivered **immediately on subscription**, without waiting for a refresh
    /// and without triggering one. The deadline in `probe.next()` is what turns "waits for the first
    /// emission instead of yielding the current value" into a failure rather than a hang.
    func testObserveDeliversCurrentMapImmediately() async {
        let source = ScriptedFlagSource(remote: [
            "greeting": .string("remote"),
            "max_retries": .int(9),
        ])
        let flags = Flags(source: source, now: { 0 })
        _ = await flags.refresh()
        let fetchesBeforeSubscribing = source.calls

        let probe = StreamProbe(flags.observe())
        let first = await probe.next(timeoutMillis: 1_000)

        XCTAssertEqual(first, ["greeting": .string("remote"), "max_retries": .int(9)])
        XCTAssertEqual(source.calls, fetchesBeforeSubscribing, "subscribing must not fetch anything")
    }

    /// A cold instance with nothing in it still yields one element — the empty map — so a consumer
    /// has a single code path instead of "wait for the first value or fall back to defaults".
    func testObserveDeliversEmptyMapOnColdStart() async {
        let flags = Flags(now: { 0 })
        let first = await firstElement(of: flags.observe(), timeoutMillis: 1_000)
        XCTAssertEqual(first, [:])
    }

    /// A successful refresh that changes the map emits; consumers re-render without polling.
    func testObserveEmitsAfterRefresh() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["greeting": .string("remote")]),
            now: { 0 }
        )
        let probe = StreamProbe(flags.observe())
        let initial = await probe.next()
        XCTAssertEqual(initial, [:])

        _ = await flags.refresh()

        let updated = await probe.next()
        XCTAssertEqual(updated, ["greeting": .string("remote")])
    }

    /// Overrides are part of the effective map, so setting and clearing one emits both times.
    func testObserveEmitsAfterOverrideChanges() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["greeting": .string("remote")]),
            config: FlagsConfig(debugOverridesEnabled: true),
            now: { 0 }
        )
        _ = await flags.refresh()

        let probe = StreamProbe(flags.observe())
        let initial = await probe.next()
        XCTAssertEqual(initial, ["greeting": .string("remote")])

        XCTAssertTrue(flags.setLocalOverride(id: "greeting", value: .string("override")).isSuccess)
        let overridden = await probe.next()
        XCTAssertEqual(overridden, ["greeting": .string("override")])

        XCTAssertTrue(flags.clearAllLocalOverrides().isSuccess)
        let cleared = await probe.next()
        XCTAssertEqual(cleared, ["greeting": .string("remote")])
    }

    /// A failed refresh changes nothing, so it must not emit.
    ///
    /// The check is indirect on purpose: after the failed refresh an **enabled** override mutation
    /// is performed, and the next element must already contain it. If the failed refresh had emitted
    /// the unchanged map, that stale element would arrive first and this assertion would fail.
    func testFailedRefreshDoesNotEmit() async {
        let source = ScriptedFlagSource([
            .success(["greeting": .string("remote")]),
            .failure(FlagsTestError.offline),
        ])
        let flags = Flags(
            source: source,
            config: FlagsConfig(debugOverridesEnabled: true),
            now: { 0 }
        )
        _ = await flags.refresh()

        let probe = StreamProbe(flags.observe())
        let initial = await probe.next()
        XCTAssertEqual(initial, ["greeting": .string("remote")])

        let failure = await flags.refresh()
        XCTAssertNotNil(failure.error)

        XCTAssertTrue(flags.setLocalOverride(id: "greeting", value: .string("override")).isSuccess)
        let afterMutation = await probe.next()
        XCTAssertEqual(afterMutation, ["greeting": .string("override")])
    }

    /// Terminating a subscription (its task being cancelled, a view going away) must not break the
    /// other subscribers — the parent's continuation table is keyed per subscriber.
    func testCancelledSubscriberDoesNotAffectOthers() async {
        let flags = Flags(source: ScriptedFlagSource(remote: ["greeting": .string("remote")]), now: { 0 })

        do {
            let probe = StreamProbe(flags.observe())
            _ = await probe.next(timeoutMillis: 200) // abandoned: its task is cancelled on scope exit
        }

        let survivor = StreamProbe(flags.observe())
        let first = await survivor.next()
        XCTAssertEqual(first, [:])
        _ = await flags.refresh()
        let second = await survivor.next()
        XCTAssertEqual(second, ["greeting": .string("remote")])
    }
}
