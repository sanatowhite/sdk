import AppKitNet
import AppKitTelemetry
import Foundation
import XCTest

@testable import AppKitNetTelemetryBridge

/// Captures the events the bridge hands to `Telemetry`, so the cross-platform field names can be
/// asserted literally — that is the whole contract this adapter exists to hold.
/// `@unchecked Sendable` because `Telemetry` now requires it (Swift 6): implementations are
/// handed to collectors that write from whichever thread produced the signal. This is a
/// single-threaded test double, so there is no lock to point at — saying that is more honest
/// than adding one that never contends.
private final class WSWebSocketTelemetrySpy: Telemetry, @unchecked Sendable {
    var isEnabled = true
    private(set) var events: [(name: String, params: [String: String])] = []

    func event(_ name: String, params: [String: String]) {
        events.append((name, params))
    }

    func screenView(_ screenName: String) {}
    func startup(_ report: StartupReport) {}
    func frame(_ report: FrameReport) {}
    func networkRequest(_ report: NetworkRequestReport) {}
    func crash(_ error: any Error, fatal: Bool) {}
    func anr(_ report: AnrReport) {}
}

final class TelemetryWebSocketMetricsSinkTests: XCTestCase {
    func testOpenedUsesTheAndroidEventNameAndFieldNames() {
        let spy = WSWebSocketTelemetrySpy()
        let sink = TelemetryWebSocketMetricsSink(telemetry: spy)

        sink.onWebSocketEvent(.opened(endpoint: "api.example.com/v1/stream", handshakeMillis: 137, attempt: 2))

        XCTAssertEqual(spy.events.count, 1)
        XCTAssertEqual(spy.events[0].name, "ws_opened")
        XCTAssertEqual(
            spy.events[0].params,
            [
                "endpoint": "api.example.com/v1/stream",
                "handshake_millis": "137",
                "attempt": "2",
            ]
        )
    }

    func testReconnectingCarriesAttemptDelayAndReason() {
        let spy = WSWebSocketTelemetrySpy()
        let sink = TelemetryWebSocketMetricsSink(telemetry: spy)

        sink.onWebSocketEvent(
            .reconnecting(
                endpoint: "api.example.com/v1/stream",
                attempt: 3,
                delayMillis: 4_000,
                reason: "The request timed out."
            )
        )

        XCTAssertEqual(spy.events[0].name, "ws_reconnecting")
        XCTAssertEqual(
            spy.events[0].params,
            [
                "endpoint": "api.example.com/v1/stream",
                "attempt": "3",
                "delay_millis": "4000",
                "reason": "The request timed out.",
            ]
        )
    }

    func testClosedCarriesEveryCounterAndTheCleanFlag() {
        let spy = WSWebSocketTelemetrySpy()
        let sink = TelemetryWebSocketMetricsSink(telemetry: spy)

        sink.onWebSocketEvent(
            .closed(
                endpoint: "api.example.com/v1/stream",
                code: 1000,
                sessionMillis: 254_000,
                messagesIn: 900,
                messagesOut: 12,
                bytesIn: 45_678,
                bytesOut: 1_024,
                clean: true
            )
        )

        XCTAssertEqual(spy.events[0].name, "ws_closed")
        XCTAssertEqual(
            spy.events[0].params,
            [
                "endpoint": "api.example.com/v1/stream",
                "code": "1000",
                "session_millis": "254000",
                "messages_in": "900",
                "messages_out": "12",
                "bytes_in": "45678",
                "bytes_out": "1024",
                // `Telemetry.event` takes `[String: String]`, so the boolean is rendered the same way
                // `TelemetryDiagnosticLogSink` renders `has_error`.
                "clean": "1",
            ]
        )
    }

    func testFailedUsesTheAndroidEventNameAndFieldNames() {
        let spy = WSWebSocketTelemetrySpy()
        let sink = TelemetryWebSocketMetricsSink(telemetry: spy)

        sink.onWebSocketEvent(
            .failed(
                endpoint: "api.example.com/v1/stream",
                reason: "network connection lost",
                sessionMillis: 5_000,
                attempt: 1
            )
        )

        XCTAssertEqual(spy.events[0].name, "ws_failed")
        XCTAssertEqual(
            spy.events[0].params,
            [
                "endpoint": "api.example.com/v1/stream",
                "reason": "network connection lost",
                "session_millis": "5000",
                "attempt": "1",
            ]
        )
    }

    func testBridgeUsesTheBackendsOwnGateInsteadOfAddingASecondOne() {
        let spy = WSWebSocketTelemetrySpy()
        spy.isEnabled = false
        let sink = TelemetryWebSocketMetricsSink(telemetry: spy)

        sink.onWebSocketEvent(.opened(endpoint: "e", handshakeMillis: 1, attempt: 0))

        // `eventIfEnabled` asks the same `isEnabled` the backend itself would ask — it is a
        // saved allocation, not a second gate. A disabled backend therefore sees nothing, and an
        // enabled one always sees the event (asserted in the tests above).
        XCTAssertTrue(spy.events.isEmpty)
    }

    func testSinkIsUsableAsAStandInForNoOpTelemetry() {
        // Several capability modules need *a* sink to exist even when no backend is configured.
        let sink = TelemetryWebSocketMetricsSink(telemetry: NoOpTelemetry.shared)
        sink.onWebSocketEvent(.opened(endpoint: "e", handshakeMillis: 0, attempt: 0))
        sink.onWebSocketEvent(
            .closed(
                endpoint: "e",
                code: 1006,
                sessionMillis: 1,
                messagesIn: 0,
                messagesOut: 0,
                bytesIn: 0,
                bytesOut: 0,
                clean: false
            )
        )
    }
}
