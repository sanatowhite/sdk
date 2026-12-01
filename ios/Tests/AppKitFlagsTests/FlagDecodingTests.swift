import AppKitCommon
import AppKitFlags
import XCTest

/// Decoding: what happens when a layer holds something the flag cannot use.
///
/// Two different mismatches, two different policies, both tested here:
/// - **wrong `FlagValue` case** (`.string` for a `Flag<Bool>`) → falls through to the next layer and
///   is recorded as a diagnostic. Never coerced.
/// - **unknown enum raw value** (right case, unknown payload) → stops at the flag's default, never
///   throws, never traps, and is also recorded.
final class FlagDecodingTests: XCTestCase {
    // MARK: - Wrong value type

    /// The remote layer sends the wrong type: the lookup **continues** to the cache.
    func testWrongTypeFallsThroughToLowerLayer() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["debug_banner": .string("definitely")]),
            cache: RecordingFlagCache(["debug_banner": .bool(true)]),
            now: { 0 }
        )
        await flags.loadCache()
        _ = await flags.refresh()

        // `true` (from the cache) — *not* `false` from `"definitely"` being coerced, and not a crash.
        XCTAssertEqual(flags.value(TestFlags.debugBanner), true)

        let diagnostics = flags.recordedDiagnostics()
        XCTAssertEqual(diagnostics.count, 1)
        let diagnostic = diagnostics.first
        XCTAssertEqual(diagnostic?.flagID, "debug_banner")
        XCTAssertEqual(diagnostic?.origin, .remote)
        XCTAssertEqual(diagnostic?.reason, .wrongType)
        XCTAssertEqual(diagnostic?.expected, "Bool")
        XCTAssertEqual(diagnostic?.received, .string("definitely"))
    }

    /// Every layer is wrong: the flag's own default is the floor, and each offending layer is
    /// diagnosed separately (the debug screen must show *both* a bad remote value and a bad cache).
    func testWrongTypeInEveryLayerFallsToDefault() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["debug_banner": .int(1)]),
            cache: RecordingFlagCache(["debug_banner": .string("TRUE")]),
            now: { 0 }
        )
        await flags.loadCache()
        _ = await flags.refresh()

        XCTAssertEqual(flags.value(TestFlags.debugBanner), false)

        let origins = Set(flags.recordedDiagnostics().map(\.origin))
        XCTAssertEqual(origins, [.remote, .cache])
    }

    /// A hot read path must not grow the diagnostic list without bound: one distinct mismatch is
    /// recorded once, no matter how many times `value(_:)` is called.
    func testDiagnosticsAreDeduplicated() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["debug_banner": .string("yes")]),
            now: { 0 }
        )
        _ = await flags.refresh()

        for _ in 0..<50 { _ = flags.value(TestFlags.debugBanner) }

        XCTAssertEqual(flags.recordedDiagnostics().count, 1)
    }

    /// A wrong-type **override** is diagnosed too — the debug screen is exactly where a human typo
    /// turns up, and it must not crash the app it is meant to debug.
    func testWrongTypeOverrideIsDiagnosedAndFallsThrough() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["debug_banner": .bool(true)]),
            config: FlagsConfig(debugOverridesEnabled: true),
            now: { 0 }
        )
        _ = await flags.refresh()
        XCTAssertTrue(flags.setLocalOverride(id: "debug_banner", value: .int(0)).isSuccess)

        XCTAssertEqual(flags.value(TestFlags.debugBanner), true)
        XCTAssertEqual(flags.recordedDiagnostics().first?.origin, .localOverride)
        XCTAssertEqual(flags.recordedDiagnostics().first?.reason, .wrongType)
    }

    // MARK: - Enums

    /// A known raw value maps to its case.
    func testEnumFlagMapsKnownRawValue() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["theme": .string("dark")]),
            now: { 0 }
        )
        _ = await flags.refresh()
        XCTAssertEqual(flags.value(TestFlags.theme), .dark)
    }

    /// An unknown raw value falls back to the default: no throw, no trap, no `nil`.
    ///
    /// The cache deliberately holds a *valid* value: this asserts the asymmetric rule — an unknown
    /// payload stops at the default instead of continuing to a lower layer, because the value came
    /// from a build that knows a case this one does not, and the older cached value could be equally
    /// stale.
    func testEnumFlagUnknownRawValueFallsToDefault() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["theme": .string("neon")]),
            cache: RecordingFlagCache(["theme": .string("dark")]),
            now: { 0 }
        )
        await flags.loadCache()
        _ = await flags.refresh()

        XCTAssertEqual(flags.value(TestFlags.theme), .light)

        let diagnostic = flags.recordedDiagnostics().first
        XCTAssertEqual(diagnostic?.reason, .unmatchedValue)
        XCTAssertEqual(diagnostic?.received, .string("neon"))
    }

    /// A wrong `FlagValue` case for an enum flag is a **type** mismatch: it falls through to the
    /// next layer like any other wrong-type value, and is not reported as `unmatchedValue`.
    func testEnumFlagWrongValueCaseFallsThrough() async {
        let flags = Flags(
            source: ScriptedFlagSource(remote: ["theme": .int(1)]),
            cache: RecordingFlagCache(["theme": .string("dark")]),
            now: { 0 }
        )
        await flags.loadCache()
        _ = await flags.refresh()

        XCTAssertEqual(flags.value(TestFlags.theme), .dark)
        XCTAssertEqual(flags.recordedDiagnostics().first?.reason, .wrongType)
    }

    // MARK: - Cold start

    /// Empty cache and no source: every flag reads its default, and nothing pretends otherwise.
    func testEmptyCacheAndNoSourceReadsDefaults() async {
        let flags = Flags(cache: InMemoryFlagCache(), now: { 0 })
        await flags.loadCache()

        XCTAssertEqual(flags.value(TestFlags.debugBanner), false)
        XCTAssertEqual(flags.value(TestFlags.maxRetries), 3)
        XCTAssertEqual(flags.value(TestFlags.greeting), "default")
        XCTAssertEqual(flags.value(TestFlags.theme), .light)
        XCTAssertEqual(flags.recordedDiagnostics(), [])

        // "No source" is a legal, non-error configuration: the outcome says "nothing changed" and
        // reports the defaults floor rather than inventing a failure.
        guard case let .success(outcome) = await flags.refresh() else {
            return XCTFail("refresh() without a source must be a no-op success")
        }
        XCTAssertFalse(outcome.updated)
        XCTAssertEqual(outcome.layer, .defaults)
        XCTAssertEqual(outcome.fetchedAtMillis, 0)
    }

    /// A source that succeeds with an empty map is a *remote* answer: the layer says so, and every
    /// flag still reads its default.
    func testEmptyRemoteSnapshotReportsRemoteLayer() async {
        let flags = Flags(source: ScriptedFlagSource(remote: [:]), now: { 42 })
        guard case let .success(outcome) = await flags.refresh() else {
            return XCTFail("an empty snapshot is still a successful fetch")
        }
        XCTAssertFalse(outcome.updated)
        XCTAssertEqual(outcome.layer, .remote)
        XCTAssertEqual(outcome.fetchedAtMillis, 42)
        XCTAssertEqual(flags.value(TestFlags.greeting), "default")
    }
}
