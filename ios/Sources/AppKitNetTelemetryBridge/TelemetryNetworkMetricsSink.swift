import AppKitNet
import AppKitTelemetry
import Foundation

/// `AppKitNet` → `AppKitTelemetry`. The iOS counterpart of Android's
/// `NetworkTelemetryBridgeModule` (`:net-telemetry-hilt`).
///
/// **Why this is its own target:** `NetworkMetricsSink` is owned by `AppKitNet`, `Telemetry` by
/// `AppKitTelemetry`, and neither module may depend on the other — an app that wants HTTP but no
/// analytics must not drag a telemetry backend in, and an app that ships telemetry for crashes
/// only must not drag the network stack in. This adapter is the only place that knows both.
///
/// The mapping is deliberately 1:1 field for field: `NetworkRequestMetrics` → `NetworkRequestReport`.
/// It exists as a type (rather than as a closure the host writes) so the field list is checked by
/// the compiler when either side grows a field, and so both platforms report the same keys.
public final class TelemetryNetworkMetricsSink: NetworkMetricsSink {
    private let telemetry: any Telemetry

    public init(telemetry: any Telemetry) {
        self.telemetry = telemetry
    }

    public func onRequestCompleted(_ metrics: NetworkRequestMetrics) {
        // No `isEnabled` guard here on purpose: gating is the backend's job (`SamplingTelemetry`,
        // a consent-aware backend). Gating in the bridge would silently drop network timings for
        // hosts whose sampling decision lives elsewhere, and `NoOpTelemetry` already makes the
        // disabled case free.
        telemetry.networkRequest(
            NetworkRequestReport(
                routeTemplate: metrics.routeTemplate,
                method: metrics.method,
                httpStatus: metrics.httpStatus,
                totalMillis: metrics.totalMillis,
                failed: metrics.failed
            )
        )
    }
}
