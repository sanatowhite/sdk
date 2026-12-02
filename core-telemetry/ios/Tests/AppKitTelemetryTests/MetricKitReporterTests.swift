import Foundation
import XCTest

@testable import AppKitTelemetry

/// Everything MetricKit can say, asserted against the *intermediate representation* rather than a
/// real `MX*` payload: those cannot be constructed by hand and do not exist on the macOS host this
/// suite runs on. The split under test is the one that matters — the arithmetic and the mapping
/// decisions live here, and only the `MX*` field reading lives behind `#if canImport(MetricKit)`.
/// `@unchecked Sendable` because `Telemetry` now requires it (Swift 6): the protocol's
/// implementations are handed to collectors that write from whichever thread produced the
/// signal. These are single-threaded test doubles — every field is touched from the test's own
/// thread, one test at a time — so there is no lock to point at, and saying so is more honest
/// than adding one that never contends.
private final class MetricSpy: Telemetry, @unchecked Sendable {
    var isEnabled = true
    private(set) var events: [(name: String, params: [String: String])] = []
    private(set) var startups: [StartupReport] = []
    private(set) var anrs: [AnrReport] = []
    private(set) var crashes: [(error: any Error, fatal: Bool)] = []
    private(set) var frames: [FrameReport] = []

    func event(_ name: String, params: [String: String]) {
        events.append((name, params))
    }

    func screenView(_ screenName: String) {}
    func startup(_ report: StartupReport) { startups.append(report) }
    func frame(_ report: FrameReport) { frames.append(report) }
    func networkRequest(_ report: NetworkRequestReport) {}
    func crash(_ error: any Error, fatal: Bool) { crashes.append((error, fatal)) }
    func anr(_ report: AnrReport) { anrs.append(report) }
}

final class MetricKitHistogramTests: XCTestCase {
    func testMeanUsesBucketEndsWeightedByCount() {
        let histogram = MetricKitHistogram(
            buckets: [
                .init(upperBoundMillis: 100, count: 1),
                .init(upperBoundMillis: 300, count: 3),
            ]
        )
        XCTAssertEqual(histogram.sampleCount, 4)
        // (100 + 300*3) / 4 = 250 — the upper bound of each bucket, i.e. an over-estimate rather
        // than an under-estimate.
        XCTAssertEqual(histogram.meanMillis, 250)
        XCTAssertEqual(histogram.totalMillis, 1_000)
    }

    func testEmptyHistogramHasNoMeanInsteadOfZero() {
        let histogram = MetricKitHistogram(buckets: [])
        XCTAssertNil(histogram.meanMillis)
        XCTAssertNil(histogram.totalMillis)
        // Reporting 0 would look like an instantaneous launch on every dashboard.
        XCTAssertEqual(histogram.sampleCount, 0)
    }
}

final class MetricKitReporterTests: XCTestCase {
    func testLaunchHistogramBecomesAColdAndAWarmStartupReport() {
        let spy = MetricSpy()
        let reporter = MetricKitReporter(telemetry: spy)

        reporter.report(
            MetricKitMetricSummary(
                launch: MetricKitLaunchSummary(
                    timeToFirstDrawMillis: 420,
                    timeToResumeMillis: 90
                )
            )
        )

        XCTAssertEqual(
            spy.startups,
            [
                StartupReport(launchType: .cold, timeToInitialDisplayMillis: 420),
                // Resume is a warm launch. Squeezing it into the cold report's
                // `timeToFullDisplayMillis` would make two different measurements one series.
                StartupReport(launchType: .warm, timeToInitialDisplayMillis: 90),
            ]
        )
        XCTAssertTrue(spy.events.isEmpty, "the typed `startup` report already carries the numbers")
    }

    func testMissingLaunchHistogramsProduceNoStartupReport() {
        let spy = MetricSpy()
        let reporter = MetricKitReporter(telemetry: spy)

        reporter.report(
            MetricKitMetricSummary(
                launch: MetricKitLaunchSummary(
                    timeToFirstDrawMillis: nil,
                    timeToResumeMillis: nil
                )
            )
        )

        XCTAssertTrue(spy.startups.isEmpty)
    }

    func testNonEmptyHangMetricCountsOneAnrAndCarriesTheDurationInTheDetailEvent() {
        let spy = MetricSpy()
        let reporter = MetricKitReporter(telemetry: spy)

        reporter.report(
            MetricKitMetricSummary(
                hang: MetricKitHangSummary(meanHangMillis: 1_500, totalHangMillis: 4_500, hangCount: 3)
            )
        )

        // "The main thread was unresponsive in this window" is one ANR-shaped fact, and `anr` is the
        // typed counter on both platforms. The milliseconds have nowhere else to go.
        XCTAssertEqual(spy.anrs, [AnrReport(source: .watchdog)])
        XCTAssertEqual(spy.events.count, 1)
        XCTAssertEqual(spy.events[0].name, "anr")
        XCTAssertEqual(spy.events[0].params["source"], "watchdog")
        XCTAssertEqual(spy.events[0].params["kind"], "metric")
        XCTAssertEqual(spy.events[0].params["hang_millis"], "4500")
        XCTAssertEqual(spy.events[0].params["mean_hang_millis"], "1500")
        XCTAssertEqual(spy.events[0].params["hang_count"], "3")
        XCTAssertEqual(spy.events[0].params["framework"], "metrickit")
    }

    func testEmptyHangMetricReportsNothing() {
        let spy = MetricSpy()
        let reporter = MetricKitReporter(telemetry: spy)

        reporter.report(
            MetricKitMetricSummary(
                hang: MetricKitHangSummary(meanHangMillis: 0, totalHangMillis: 0, hangCount: 0)
            )
        )

        XCTAssertTrue(spy.anrs.isEmpty)
        XCTAssertTrue(spy.events.isEmpty)
    }

    func testHangDiagnosticCountsOneAnrAndReportsItsDuration() {
        let spy = MetricSpy()
        let reporter = MetricKitReporter(telemetry: spy)

        reporter.report(
            MetricKitDiagnosticSummary(
                hangs: [
                    MetricKitHangDiagnosticSummary(hangMillis: 2_300, hasCallStack: true),
                    MetricKitHangDiagnosticSummary(hangMillis: 1_100, hasCallStack: false),
                ]
            )
        )

        XCTAssertEqual(spy.anrs.count, 2, "one hang diagnostic is one ANR")
        XCTAssertEqual(spy.events.map { $0.name }, ["anr", "anr"])
        XCTAssertEqual(spy.events[0].params["kind"], "diagnostic")
        XCTAssertEqual(spy.events[0].params["hang_millis"], "2300")
        XCTAssertEqual(spy.events[0].params["has_call_stack"], "1")
        XCTAssertEqual(spy.events[1].params["has_call_stack"], "0")
        XCTAssertNil(spy.events[0].params["mean_hang_millis"], "absent, not an empty string")
    }

    func testCrashDiagnosticGoesOnlyThroughTheCrashChannel() {
        let spy = MetricSpy()
        let reporter = MetricKitReporter(telemetry: spy)

        reporter.report(
            MetricKitDiagnosticSummary(
                crashes: [
                    MetricKitCrashDiagnosticSummary(
                        exceptionType: "EXC_BAD_ACCESS",
                        signal: 11,
                        terminationReason: "Namespace SIGNAL, code 11",
                        hasCallStack: true
                    )
                ]
            )
        )

        XCTAssertEqual(spy.crashes.count, 1)
        XCTAssertTrue(spy.crashes[0].fatal)
        let error = spy.crashes[0].error as? MetricKitCrashError
        XCTAssertEqual(error?.exceptionType, "EXC_BAD_ACCESS")
        XCTAssertEqual(error?.signal, 11)
        XCTAssertEqual(error?.terminationReason, "Namespace SIGNAL, code 11")
        XCTAssertEqual(error?.hasCallStack, true)
        // No companion event on purpose: `SamplingTelemetry` samples `event` but never `crash`, so a
        // crash detail event would vanish in exactly the sessions where it matters.
        XCTAssertTrue(spy.events.isEmpty)
    }

    func testNothingIsReportedForAnEmptyPayload() {
        let spy = MetricSpy()
        let reporter = MetricKitReporter(telemetry: spy)

        reporter.report(MetricKitMetricSummary())
        reporter.report(MetricKitDiagnosticSummary())

        XCTAssertTrue(spy.startups.isEmpty)
        XCTAssertTrue(spy.anrs.isEmpty)
        XCTAssertTrue(spy.crashes.isEmpty)
        XCTAssertTrue(spy.events.isEmpty)
    }

    func testCollectorIsOffByDefaultAndNeverInstallsItself() {
        let reporter = MetricKitReporter(telemetry: MetricSpy())
        let collector = MetricKitCollector(reporter: reporter)

        // Default-off is the iOS form of "collectors never self-register": a host that never opts
        // in gets `false` and no subscription. On macOS this is also the only reachable path, since
        // MetricKit has no usable API here — which is what keeps the module building and testing on
        // this host.
        XCTAssertFalse(collector.install())
        XCTAssertFalse(collector.isRunning)
        collector.uninstall()
        XCTAssertFalse(collector.isRunning)
    }

    func testCollectorIsUsableAsAStandInForNoOpTelemetry() {
        // The "no backend configured" path must still be a valid reporter: a host can wire
        // MetricKit before it has any analytics backend.
        let reporter = MetricKitReporter(telemetry: NoOpTelemetry.shared)
        reporter.report(
            MetricKitDiagnosticSummary(
                crashes: [
                    MetricKitCrashDiagnosticSummary(
                        exceptionType: nil,
                        signal: nil,
                        terminationReason: nil,
                        hasCallStack: false
                    )
                ],
                hangs: [MetricKitHangDiagnosticSummary(hangMillis: 1_000, hasCallStack: false)]
            )
        )
    }
}
