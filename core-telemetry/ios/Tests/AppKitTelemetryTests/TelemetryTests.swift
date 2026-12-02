import XCTest
@testable import AppKitTelemetry

/// `@unchecked Sendable` because `Telemetry` now requires it (Swift 6): the protocol's
/// implementations are handed to collectors that write from whichever thread produced the
/// signal. These are single-threaded test doubles — every field is touched from the test's own
/// thread, one test at a time — so there is no lock to point at, and saying so is more honest
/// than adding one that never contends.
private final class SpyTelemetry: Telemetry, @unchecked Sendable {
    var isEnabled = true
    private(set) var events: [String] = []
    private(set) var crashes: [Bool] = []
    private(set) var frames = 0

    func event(_ name: String, params: [String: String]) { events.append(name) }
    func screenView(_ screenName: String) { events.append("screen:\(screenName)") }
    func startup(_ report: StartupReport) { events.append("startup") }
    func frame(_ report: FrameReport) { frames += 1 }
    func networkRequest(_ report: NetworkRequestReport) { events.append("net") }
    func crash(_ error: any Error, fatal: Bool) { crashes.append(fatal) }
    func anr(_ report: AnrReport) { events.append("anr") }
}

final class SamplingTelemetryTests: XCTestCase {
    func testSessionOutsideSampleRateReportsNothing() {
        let spy = SpyTelemetry()
        let sampling = SamplingTelemetry(delegate: spy, sampleRate: 0.25, randomValue: 0.9)
        XCTAssertFalse(sampling.isEnabled)

        sampling.event("a", params: [:])
        sampling.screenView("Home")
        sampling.frame(FrameReport(screenName: "Home", totalFrames: 10, jankyFrames: 1, jankyFrameRatio: 0.1))

        XCTAssertTrue(spy.events.isEmpty)
        XCTAssertEqual(spy.frames, 0)
    }

    func testCrashBypassesSampling() {
        // The one rule with no exception: sampling crashes systematically under-reports them.
        let spy = SpyTelemetry()
        let sampling = SamplingTelemetry(delegate: spy, sampleRate: 0, randomValue: 0.5)
        XCTAssertFalse(sampling.isEnabled)

        sampling.crash(TestCrash(), fatal: true)
        XCTAssertEqual(spy.crashes.count, 1)
        XCTAssertEqual(spy.crashes.first, true)
    }

    func testInsideSampleRateForwardsEverything() {
        let spy = SpyTelemetry()
        let sampling = SamplingTelemetry(delegate: spy, sampleRate: 1, randomValue: 0.5)
        sampling.event("a", params: ["k": "v"])
        sampling.anr(AnrReport(source: .watchdog))
        XCTAssertEqual(spy.events, ["a", "anr"])
    }

    private struct TestCrash: Error {}
}

final class CompositeTelemetryTests: XCTestCase {
    func testFanOutReachesEveryBackend() {
        let first = SpyTelemetry()
        let second = SpyTelemetry()
        let composite = CompositeTelemetry([first, second])

        composite.event("boot", params: [:])
        composite.crash(TestCrash(), fatal: false)

        XCTAssertEqual(first.events, ["boot"])
        XCTAssertEqual(second.events, ["boot"])
        XCTAssertEqual(first.crashes.count, 1)
        XCTAssertEqual(second.crashes.count, 1)
    }

    func testCrashReachesDisabledBackends() {
        let disabled = SpyTelemetry()
        disabled.isEnabled = false
        let composite = CompositeTelemetry([disabled])
        composite.crash(TestCrash(), fatal: true)
        XCTAssertEqual(disabled.crashes.count, 1)
    }

    func testIsEnabledIsTrueIfAnyBackendIsEnabled() {
        let enabled = SpyTelemetry()
        let disabled = SpyTelemetry()
        disabled.isEnabled = false
        XCTAssertTrue(CompositeTelemetry([disabled, enabled]).isEnabled)
        XCTAssertFalse(CompositeTelemetry([disabled]).isEnabled)
    }

    private struct TestCrash: Error {}
}

final class NoOpTelemetryTests: XCTestCase {
    func testNoOpIsDisabledAndSilent() {
        let telemetry = NoOpTelemetry()
        XCTAssertFalse(telemetry.isEnabled)
        telemetry.event("ignored", params: [:])
        telemetry.crash(TestCrash(), fatal: true)
    }

    func testEventIfEnabledSkipsParamConstruction() {
        var constructed = false
        NoOpTelemetry().eventIfEnabled("x") {
            constructed = true
            return [:]
        }
        XCTAssertFalse(constructed)
    }

    private struct TestCrash: Error {}
}

final class DiagnosticLogSinkTests: XCTestCase {
    func testInMemorySinkKeepsLinesInOrder() {
        let sink = InMemoryDiagnosticLogSink()
        sink.log(level: .info, tag: "a", message: "one", error: nil)
        sink.log(level: .fatal, tag: "b", message: "two", error: TestCrash())

        XCTAssertEqual(sink.lines.count, 2)
        XCTAssertEqual(sink.lines[0].level, .info)
        XCTAssertFalse(sink.lines[0].hasError)
        XCTAssertTrue(sink.lines[1].hasError)
    }

    func testTelemetryBridgeReportsCrashOnlyForSevereLevels() {
        let spy = SpyTelemetry()
        let sink = TelemetryDiagnosticLogSink(telemetry: spy)
        sink.log(level: .info, tag: "t", message: "fine", error: TestCrash())
        XCTAssertTrue(spy.crashes.isEmpty)

        sink.log(level: .fatal, tag: "t", message: "boom", error: TestCrash())
        XCTAssertEqual(spy.crashes.count, 1)
    }

    private struct TestCrash: Error {}
}
