import AppKitCommon
import AppKitFlags
import XCTest

/// The precedence matrix — the one rule of this module.
///
/// `localOverride` (only when enabled) > `remote` > `cache` > `default`.
///
/// Every case below is built from a **fresh `Flags`** so the assertion names exactly one arrow of
/// that chain. A single instance exercising all four layers at once would pass even if two arrows
/// were inverted, which is the failure mode this file exists to prevent.
final class FlagPrecedenceTests: XCTestCase {
    // MARK: - The matrix

    /// cache only → the cache wins over the default.
    func testCacheBeatsDefault() async {
        let flags = Flags(
            cache: RecordingFlagCache(["greeting": .string("cache")]),
            now: { 0 }
        )
        await flags.loadCache()
        XCTAssertEqual(flags.value(TestFlags.greeting), "cache")
    }

    /// remote + cache → the remote wins over the cache.
    func testRemoteBeatsCache() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["greeting": .string("remote")]),
            cache: RecordingFlagCache(["greeting": .string("cache")]),
            now: { 0 }
        )
        await flags.loadCache()
        _ = await flags.refresh()
        XCTAssertEqual(flags.value(TestFlags.greeting), "remote")
    }

    /// Nothing anywhere → the flag's own default is the floor. `value(_:)` can never fail.
    func testDefaultIsTheFloor() async {
        let flags = Flags(now: { 0 })
        await flags.loadCache()
        XCTAssertEqual(flags.value(TestFlags.greeting), "default")
        XCTAssertEqual(flags.value(TestFlags.maxRetries), 3)
        XCTAssertEqual(flags.value(TestFlags.debugBanner), false)
    }

    /// Debug override enabled → the override wins over **everything**, including a remote value.
    func testLocalOverrideBeatsRemote() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["greeting": .string("remote")]),
            cache: RecordingFlagCache(["greeting": .string("cache")]),
            config: FlagsConfig(debugOverridesEnabled: true),
            now: { 0 }
        )
        await flags.loadCache()
        _ = await flags.refresh()

        let setResult = flags.setLocalOverride(id: "greeting", value: .string("override"))
        XCTAssertTrue(setResult.isSuccess)
        XCTAssertEqual(flags.value(TestFlags.greeting), "override")
        XCTAssertEqual(flags.describeOverrides(), ["greeting": .string("override")])

        // Clearing it re-exposes the remote value immediately — the override is a layer, not a copy.
        XCTAssertTrue(flags.clearLocalOverride(id: "greeting").isSuccess)
        XCTAssertEqual(flags.value(TestFlags.greeting), "remote")
        XCTAssertEqual(flags.describeOverrides(), [:])
    }

    /// Per-flag precedence, not per-snapshot: an override for one id must not disturb another id
    /// that is resolved from the remote layer.
    func testOverrideIsScopedToOneFlag() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: [
                "greeting": .string("remote"),
                "max_retries": .int(9),
            ]),
            config: FlagsConfig(debugOverridesEnabled: true),
            now: { 0 }
        )
        _ = await flags.refresh()
        flags.setLocalOverride(id: "greeting", value: .string("override"))

        XCTAssertEqual(flags.value(TestFlags.greeting), "override")
        XCTAssertEqual(flags.value(TestFlags.maxRetries), 9)
        XCTAssertEqual(flags.value(TestFlags.debugBanner), false)
    }

    // MARK: - Gating

    /// With `debugOverridesEnabled == false` the mutators **fail loudly** and store nothing, and no
    /// override can ever reach the effective value.
    func testOverridesAreRejectedWhenDisabled() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["greeting": .string("remote")]),
            config: FlagsConfig(debugOverridesEnabled: false),
            now: { 0 }
        )
        _ = await flags.refresh()

        for result in [
            flags.setLocalOverride(id: "greeting", value: .string("override")),
            flags.clearLocalOverride(id: "greeting"),
            flags.clearAllLocalOverrides(),
        ] {
            guard case let .failure(error) = result else {
                return XCTFail("a release-configured Flags must refuse override mutation")
            }
            XCTAssertEqual((error as? FlagsError)?.kind, .overridesDisabled)
        }

        // Nothing was stored, so nothing leaks into the effective value.
        XCTAssertEqual(flags.describeOverrides(), [:])
        XCTAssertEqual(flags.value(TestFlags.greeting), "remote")
    }

    /// The disabled path must not even *emit*: a rejected override changes no observable state.
    func testRejectedOverrideDoesNotEmit() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["greeting": .string("remote")]),
            now: { 0 }
        )
        _ = await flags.refresh()

        let probe = StreamProbe(flags.observe())
        let initial = await probe.next()
        XCTAssertEqual(initial, ["greeting": .string("remote")])

        _ = flags.setLocalOverride(id: "greeting", value: .string("override"))

        let after = await probe.next(timeoutMillis: 500)
        XCTAssertNil(after, "a rejected override must not publish a value")
    }
}
