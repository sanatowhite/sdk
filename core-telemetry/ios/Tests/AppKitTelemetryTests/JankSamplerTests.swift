import Foundation
import XCTest

@testable import AppKitTelemetry

/// Records what the sampler actually reported, per channel. Distinct name from the spy in
/// `TelemetryTests.swift` on purpose — two `private` classes of the same name in one module is legal
/// but makes a test failure's stack trace ambiguous to read.
/// `@unchecked Sendable` because `Telemetry` now requires it (Swift 6): the protocol's
/// implementations are handed to collectors that write from whichever thread produced the
/// signal. These are single-threaded test doubles — every field is touched from the test's own
/// thread, one test at a time — so there is no lock to point at, and saying so is more honest
/// than adding one that never contends.
private final class JankSpy: Telemetry, @unchecked Sendable {
    struct Event: Equatable {
        let name: String
        let params: [String: String]
    }

    var isEnabled = true
    private(set) var events: [Event] = []
    private(set) var frameReports: [FrameReport] = []
    private(set) var anrs: [AnrReport] = []
    private(set) var crashes: [Bool] = []

    func event(_ name: String, params: [String: String]) {
        events.append(Event(name: name, params: params))
    }

    func screenView(_ screenName: String) {}
    func startup(_ report: StartupReport) {}
    func networkRequest(_ report: NetworkRequestReport) {}
    func crash(_ error: any Error, fatal: Bool) { crashes.append(fatal) }
    func anr(_ report: AnrReport) { anrs.append(report) }

    func frame(_ report: FrameReport) { frameReports.append(report) }
}

private final class TestClock {
    private let lock = NSLock()
    private var millis: Int64

    init(_ millis: Int64) {
        self.millis = millis
    }

    var now: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return millis
    }

    func advance(to value: Int64) {
        lock.lock()
        millis = value
        lock.unlock()
    }
}

final class JankSamplerTests: XCTestCase {
    func testFramesBelowBothThresholdsReportNoJankEvent() {
        let spy = JankSpy()
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 100, reportCooldownMillis: 0),
            screenName: "Home",
            nowMillis: { 0 }
        )

        for _ in 0..<30 {
            sampler.record(frameDurationMillis: 8)
        }

        // 8 ms frames are not stalls: no per-frame event at all, which is the whole reason the
        // report threshold exists as a separate knob from the janky-frame threshold.
        XCTAssertTrue(spy.events.isEmpty)
        XCTAssertEqual(sampler.longestFrameMillis, 8)

        sampler.flush()
        XCTAssertEqual(
            spy.frameReports,
            [FrameReport(screenName: "Home", totalFrames: 30, jankyFrames: 0, jankyFrameRatio: 0)]
        )
    }

    func testOneSlowFrameIsReportedOnceWithItsDurationAndDroppedFrames() {
        let spy = JankSpy()
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 100, reportCooldownMillis: 5_000),
            screenName: "Home",
            nowMillis: { 1_000 }
        )

        sampler.record(frameDurationMillis: 8)
        sampler.record(frameDurationMillis: 8)
        sampler.record(frameDurationMillis: 250)

        XCTAssertEqual(spy.events.count, 1)
        let event = spy.events[0]
        XCTAssertEqual(event.name, "jank")
        XCTAssertEqual(event.params["screen_name"], "Home")
        XCTAssertEqual(event.params["frame_millis"], "250")
        // 250 ms at a 16 ms budget = ~16 frames, i.e. 15 dropped after the one that was rendered.
        XCTAssertEqual(event.params["dropped_frames"], "15")
        XCTAssertEqual(event.params["longest_frame_millis"], "250")
        XCTAssertEqual(event.params["janky_frames"], "1")
        XCTAssertEqual(event.params["total_frames"], "3")

        sampler.flush()
        XCTAssertEqual(
            spy.frameReports,
            [FrameReport(screenName: "Home", totalFrames: 3, jankyFrames: 1, jankyFrameRatio: 1.0 / 3.0)]
        )
    }

    func testSecondSlowFrameInsideTheCooldownIsSuppressedAndTheAggregateStillCountsIt() {
        let spy = JankSpy()
        let clock = TestClock(10_000)
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 100, reportCooldownMillis: 5_000),
            nowMillis: { clock.now }
        )

        sampler.record(frameDurationMillis: 200)
        XCTAssertEqual(spy.events.count, 1)

        clock.advance(to: 10_500)
        sampler.record(frameDurationMillis: 200)
        // Suppressed: one event per cooldown window, not one per stalled frame. A device that
        // stalls for a second would otherwise emit ~60 events and rate-limit the backend.
        XCTAssertEqual(spy.events.count, 1)

        clock.advance(to: 20_000)
        sampler.record(frameDurationMillis: 300)
        XCTAssertEqual(spy.events.count, 2)

        sampler.flush()
        // The aggregate is unaffected by the event cooldown: all three frames are counted.
        XCTAssertEqual(spy.frameReports.count, 1)
        XCTAssertEqual(spy.frameReports[0].totalFrames, 3)
        XCTAssertEqual(spy.frameReports[0].jankyFrames, 3)
    }

    func testLongestFrameIsTrackedPerWindow() {
        let spy = JankSpy()
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 10_000, reportCooldownMillis: 0),
            nowMillis: { 0 }
        )

        sampler.record(frameDurationMillis: 12)
        sampler.record(frameDurationMillis: 90)
        sampler.record(frameDurationMillis: 20)
        XCTAssertEqual(sampler.longestFrameMillis, 90)

        sampler.flush()
        // Flushing starts a new window; a stale longest frame would keep blaming the next window.
        XCTAssertEqual(sampler.longestFrameMillis, 0)
        sampler.flush()
        XCTAssertEqual(spy.frameReports.count, 1, "an empty window reports nothing")
    }

    func testFramesAreAttributedToTheScreenActiveWhenTheyWereRecorded() {
        let spy = JankSpy()
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 10_000, reportCooldownMillis: 0),
            screenName: "Home",
            nowMillis: { 0 }
        )

        sampler.record(frameDurationMillis: 8)
        sampler.setScreen("Settings")
        sampler.record(frameDurationMillis: 8)
        sampler.record(frameDurationMillis: 8)
        XCTAssertEqual(sampler.screenName, "Settings")

        sampler.flush()
        // Two reports, one per screen — the same per-screen split Android's `ScreenJankReporter`
        // sends (it reads the label off JankStats' own state rather than an external "current
        // screen" variable, for exactly this attribution reason).
        XCTAssertEqual(spy.frameReports.count, 2)
        XCTAssertEqual(spy.frameReports[0].screenName, "Home")
        XCTAssertEqual(spy.frameReports[0].totalFrames, 1)
        XCTAssertEqual(spy.frameReports[1].screenName, "Settings")
        XCTAssertEqual(spy.frameReports[1].totalFrames, 2)
    }

    func testNonFiniteAndNegativeDurationsAreIgnored() {
        let spy = JankSpy()
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(),
            nowMillis: { 0 }
        )

        // A `CADisplayLink` driver that reported its first absolute timestamp would land here; the
        // guard is what keeps one bogus giant frame out of every session's aggregate.
        sampler.record(frameDurationMillis: .nan)
        sampler.record(frameDurationMillis: .infinity)
        sampler.record(frameDurationMillis: -5)
        sampler.record(frameDurationMillis: 8)

        sampler.flush()
        XCTAssertEqual(spy.frameReports.count, 1)
        XCTAssertEqual(spy.frameReports[0].totalFrames, 1)
        XCTAssertTrue(spy.events.isEmpty)
    }

    func testDisabledBackendCostsNothingAndReportsNothing() {
        let spy = JankSpy()
        spy.isEnabled = false
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 100, reportCooldownMillis: 0),
            nowMillis: { 0 }
        )

        sampler.record(frameDurationMillis: 500)
        // `eventIfEnabled` skips building params entirely for an off backend; the typed `frame`
        // call still goes out and the backend drops it, exactly as on Android.
        XCTAssertTrue(spy.events.isEmpty)
        sampler.flush()
        XCTAssertEqual(spy.frameReports.count, 1)
    }
}

final class JankMonitorTests: XCTestCase {
    private func makeSampler(_ spy: JankSpy) -> JankSampler {
        JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 10_000, reportCooldownMillis: 0),
            screenName: "Home",
            nowMillis: { 0 }
        )
    }

    func testCollectionIsOffByDefaultAndNeverSelfStarts() {
        let spy = JankSpy()
        let driver = ManualJankFrameDriver()
        let monitor = JankMonitor(sampler: makeSampler(spy), driver: driver)

        XCTAssertFalse(monitor.isEnabled)
        XCTAssertFalse(monitor.start(), "an opted-out host must not be able to collect")
        XCTAssertFalse(monitor.isRunning)
        XCTAssertFalse(driver.isRunning)
    }

    func testStartWithoutADriverIsAnHonestRefusal() {
        let spy = JankSpy()
        let monitor = JankMonitor(sampler: makeSampler(spy))
        monitor.isEnabled = true
        // No frame source on this host: return `false` rather than pretending to collect.
        XCTAssertFalse(monitor.start())
        XCTAssertFalse(monitor.isRunning)
    }

    func testEnabledMonitorWithAManualDriverFeedsTheSamplerAndStopsCleanly() {
        let spy = JankSpy()
        let driver = ManualJankFrameDriver()
        let monitor = JankMonitor(sampler: makeSampler(spy), driver: driver)

        monitor.isEnabled = true
        XCTAssertTrue(monitor.start())
        XCTAssertTrue(driver.isRunning)

        driver.deliver(frameDurationMillis: 8)
        driver.deliver(frameDurationMillis: 8)
        monitor.flush()
        XCTAssertEqual(spy.frameReports.first?.totalFrames, 2)

        // Turning the switch off stops the driver immediately — consent withdrawn must stop
        // collection now, not at the next flush.
        monitor.isEnabled = false
        XCTAssertFalse(monitor.isRunning)
        XCTAssertFalse(driver.isRunning)
        driver.deliver(frameDurationMillis: 500)
        monitor.flush()
        XCTAssertEqual(spy.frameReports.count, 1, "frames delivered after stop must not be collected")
    }
}
