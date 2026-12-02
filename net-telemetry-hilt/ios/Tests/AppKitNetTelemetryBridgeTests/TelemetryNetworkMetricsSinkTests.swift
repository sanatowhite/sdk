import AppKitNet
import AppKitTelemetry
import Foundation
import XCTest

@testable import AppKitNetTelemetryBridge

/// Captures the reports the bridge hands to `Telemetry`, so the mapping can be asserted field by
/// field (the whole point of having a typed adapter instead of a closure the host writes).
/// `@unchecked Sendable` because `Telemetry` now requires it (Swift 6): implementations are
/// handed to collectors that write from whichever thread produced the signal. This is a
/// single-threaded test double, so there is no lock to point at — saying that is more honest
/// than adding one that never contends.
private final class SpyTelemetry: Telemetry, @unchecked Sendable {
    var isEnabled = true
    private(set) var networkReports: [NetworkRequestReport] = []

    func event(_ name: String, params: [String: String]) {}
    func screenView(_ screenName: String) {}
    func startup(_ report: StartupReport) {}
    func frame(_ report: FrameReport) {}

    func networkRequest(_ report: NetworkRequestReport) {
        networkReports.append(report)
    }

    func crash(_ error: any Error, fatal: Bool) {}
    func anr(_ report: AnrReport) {}
}

final class TelemetryNetworkMetricsSinkTests: XCTestCase {
    func testEveryMetricFieldIsMappedWithoutLoss() {
        let spy = SpyTelemetry()
        let sink = TelemetryNetworkMetricsSink(telemetry: spy)

        sink.onRequestCompleted(
            NetworkRequestMetrics(
                routeTemplate: "GET /v1/users/{id}",
                method: "GET",
                httpStatus: 200,
                totalMillis: 137,
                failed: false
            )
        )

        XCTAssertEqual(spy.networkReports.count, 1)
        let report = spy.networkReports[0]
        XCTAssertEqual(report.routeTemplate, "GET /v1/users/{id}")
        XCTAssertEqual(report.method, "GET")
        XCTAssertEqual(report.httpStatus, 200)
        XCTAssertEqual(report.totalMillis, 137)
        XCTAssertFalse(report.failed)
    }

    func testTransportFailureKeepsANilStatusAndTheFailedFlag() {
        let spy = SpyTelemetry()
        let sink = TelemetryNetworkMetricsSink(telemetry: spy)

        sink.onRequestCompleted(
            NetworkRequestMetrics(
                routeTemplate: "POST /v1/orders",
                method: "POST",
                httpStatus: nil,
                totalMillis: 30000,
                failed: true
            )
        )

        XCTAssertEqual(spy.networkReports.count, 1)
        // A transport failure has no status. Collapsing it to 0 (or to -1) would show up in
        // dashboards as a status code that never existed.
        XCTAssertNil(spy.networkReports[0].httpStatus)
        XCTAssertTrue(spy.networkReports[0].failed)
        XCTAssertEqual(spy.networkReports[0].totalMillis, 30000)
    }

    func testBridgeDoesNotGateOnIsEnabled() {
        let spy = SpyTelemetry()
        spy.isEnabled = false
        let sink = TelemetryNetworkMetricsSink(telemetry: spy)

        sink.onRequestCompleted(
            NetworkRequestMetrics(routeTemplate: "GET /ping", method: "GET", httpStatus: 200, totalMillis: 1, failed: false)
        )

        // Gating is the backend's job (`SamplingTelemetry` / a consent-aware backend). A bridge
        // that also gated would silently drop timings for hosts whose sampling decision lives
        // elsewhere.
        XCTAssertEqual(spy.networkReports.count, 1)
    }

    func testSinkIsUsableAsAStandInForNoOpTelemetry() {
        // The "no backend configured" path must still be a valid sink: several capability
        // modules need *a* sink to exist.
        let sink = TelemetryNetworkMetricsSink(telemetry: NoOpTelemetry.shared)
        sink.onRequestCompleted(
            NetworkRequestMetrics(routeTemplate: "GET /x", method: "GET", httpStatus: 500, totalMillis: 2, failed: true)
        )
    }
}
