import AppKitNet
import AppKitTelemetry
import Foundation

/// `AppKitNet` → `AppKitTelemetry`, the WebSocket half of Android's
/// `NetworkTelemetryBridgeModule` (`:net-telemetry-hilt`).
///
/// **Why this is not in either Tier-1 module:** `WebSocketMetricsSink` is owned by `AppKitNet`,
/// `Telemetry` by `AppKitTelemetry`, and neither may depend on the other — an app that speaks
/// WebSocket but ships no analytics must not drag a telemetry backend in, and an app with crash
/// telemetry only must not drag the network stack in. This adapter is the only place that knows
/// both, and `tools/check-module-graph.swift` enforces that only the host's composition root uses it.
///
/// **Event names and field names are deliberately identical to Android's**, so one dashboard can
/// serve both platforms without a per-platform field map:
///
/// | event | fields |
/// |---|---|
/// | `ws_opened` | `endpoint`, `handshake_millis`, `attempt` |
/// | `ws_reconnecting` | `endpoint`, `attempt`, `delay_millis`, `reason` |
/// | `ws_closed` | `endpoint`, `code`, `session_millis`, `messages_in`, `messages_out`, `bytes_in`, `bytes_out`, `clean` |
/// | `ws_failed` | `endpoint`, `reason`, `session_millis`, `attempt` |
///
/// Two encoding notes that follow from this module's `Telemetry.event` taking
/// `[String: String]` (Android takes `Map<String, Any?>`): every numeric value is rendered as a
/// decimal string, and the boolean `clean` is `"1"`/`"0"` — the same convention
/// `TelemetryDiagnosticLogSink` uses for `has_error`. A backend that needs the number back parses it;
/// typing the dictionary as `Any` to avoid that would cost `Sendable` at every call site.
public final class TelemetryWebSocketMetricsSink: WebSocketMetricsSink {
    private let telemetry: any Telemetry

    public init(telemetry: any Telemetry) {
        self.telemetry = telemetry
    }

    public func onWebSocketEvent(_ event: WebSocketMetricEvent) {
        // `eventIfEnabled` (rather than a bare `event`) is what Android's bridge uses too: it skips
        // building `params` for a backend that is off. It is *not* a second gate — it asks the same
        // `isEnabled` the backend itself would ask — so a host whose sampling decision lives in the
        // backend keeps the identical behaviour, just without the allocation.
        telemetry.eventIfEnabled(event.name) { Self.params(for: event) }
    }

    /// `internal` so the field mapping is assertable in tests without making it public API.
    static func params(for event: WebSocketMetricEvent) -> [String: String] {
        switch event {
        case let .opened(endpoint, handshakeMillis, attempt):
            return [
                "endpoint": endpoint,
                "handshake_millis": String(handshakeMillis),
                "attempt": String(attempt),
            ]
        case let .reconnecting(endpoint, attempt, delayMillis, reason):
            return [
                "endpoint": endpoint,
                "attempt": String(attempt),
                "delay_millis": String(delayMillis),
                "reason": reason,
            ]
        case let .closed(
            endpoint,
            code,
            sessionMillis,
            messagesIn,
            messagesOut,
            bytesIn,
            bytesOut,
            clean
        ):
            return [
                "endpoint": endpoint,
                "code": String(code),
                "session_millis": String(sessionMillis),
                "messages_in": String(messagesIn),
                "messages_out": String(messagesOut),
                "bytes_in": String(bytesIn),
                "bytes_out": String(bytesOut),
                "clean": clean ? "1" : "0",
            ]
        case let .failed(endpoint, reason, sessionMillis, attempt):
            return [
                "endpoint": endpoint,
                "reason": reason,
                "session_millis": String(sessionMillis),
                "attempt": String(attempt),
            ]
        }
    }
}
