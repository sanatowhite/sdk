import Foundation

/// Where per-request network timings go.
///
/// Owned by `AppKitNet`, **not** by `AppKitTelemetry` — exactly why Android's
/// `NetworkMetricsSink` lives in `:core-net`: it keeps the two capability modules free of an
/// edge between them. The bridge (a `NetworkMetricsSink` implementation that forwards into
/// `Telemetry`) lives in the app's composition root, not in either module.
public struct NetworkRequestMetrics: Equatable {
    public let routeTemplate: String
    public let method: String
    public let httpStatus: Int?
    public let totalMillis: Int64
    public let failed: Bool

    public init(
        routeTemplate: String,
        method: String,
        httpStatus: Int?,
        totalMillis: Int64,
        failed: Bool
    ) {
        self.routeTemplate = routeTemplate
        self.method = method
        self.httpStatus = httpStatus
        self.totalMillis = totalMillis
        self.failed = failed
    }
}

public protocol NetworkMetricsSink: AnyObject {
    func onRequestCompleted(_ metrics: NetworkRequestMetrics)
}

/// Adapter so a host can pass a closure instead of declaring a type.
public final class ClosureNetworkMetricsSink: NetworkMetricsSink {
    private let handler: (NetworkRequestMetrics) -> Void

    public init(_ handler: @escaping (NetworkRequestMetrics) -> Void) {
        self.handler = handler
    }

    public func onRequestCompleted(_ metrics: NetworkRequestMetrics) {
        handler(metrics)
    }
}

/// Collects metrics in memory. Used by tests and by debug tooling; not shipped as the
/// default sink (that would silently retain every request forever).
public final class RecordingNetworkMetricsSink: NetworkMetricsSink {
    private let lock = NSLock()
    private var storage: [NetworkRequestMetrics] = []

    public init() {}

    public func onRequestCompleted(_ metrics: NetworkRequestMetrics) {
        lock.lock()
        storage.append(metrics)
        lock.unlock()
    }

    public var recorded: [NetworkRequestMetrics] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
