import Foundation

/// Where long-lived-connection telemetry goes.
///
/// Owned by `AppKitNet` (not `AppKitTelemetry`), for exactly the reason Android's
/// `core-net/android/src/main/kotlin/io/sanato/appkit/core/net/ws/WebSocketMetricsSink.kt` is owned by
/// `:core-net`: the module that knows when a socket opened must not have to know what a
/// telemetry backend is. The adapter that forwards into `Telemetry` lives in the Tier-3 bridge
/// (`AppKitNetTelemetryBridge`), never here.
///
/// Deliberately **not** `NetworkMetricsSink` again: that protocol's shape is "one callback per
/// request" (`routeTemplate`/`method`/`httpStatus`/`totalMillis`/`failed`). A socket has no
/// method and no status, `totalMillis` cannot express "this session lasted 4 minutes and carried
/// 900 messages", and — the part that actually matters — its *frequency model* is wrong: a busy
/// socket would produce several events per second. Android reached the same conclusion; this is
/// the mirror image, event for event and field for field.
public protocol WebSocketMetricsSink: AnyObject {
    /// Called from the connection's own task (and from `close()`), so implementations must be
    /// thread-safe. The shipped sinks are.
    func onWebSocketEvent(_ event: WebSocketMetricEvent)
}

/// One thing that happened on a socket.
///
/// An enum rather than one struct with optional fields: `opened` has no `code`, `failed` has no
/// message counters, and a consumer switching on the case cannot read a field that does not
/// apply. Adding a case later is additive for anything that has a `default`.
public enum WebSocketMetricEvent: Equatable, Sendable {
    /// A handshake succeeded. `attempt` is how many failures preceded it (0 on the first try).
    case opened(endpoint: String, handshakeMillis: Int64, attempt: Int)

    /// A backoff pause started. `attempt` is the 1-based count of failures so far.
    case reconnecting(endpoint: String, attempt: Int, delayMillis: Int64, reason: String)

    /// A session ended normally. Message counters are the whole session's, reported **once** —
    /// there is intentionally no per-message event (see `WebSocketMetricsSink`).
    case closed(
        endpoint: String,
        code: Int,
        sessionMillis: Int64,
        messagesIn: Int64,
        messagesOut: Int64,
        bytesIn: Int64,
        bytesOut: Int64,
        clean: Bool
    )

    /// A connection attempt or a session died abnormally. `attempt` is 1-based.
    case failed(endpoint: String, reason: String, sessionMillis: Int64, attempt: Int)

    /// The `host + path` this event is about — the endpoint, never the full URL.
    public var endpoint: String {
        switch self {
        case let .opened(endpoint, _, _): return endpoint
        case let .reconnecting(endpoint, _, _, _): return endpoint
        case let .closed(endpoint, _, _, _, _, _, _, _): return endpoint
        case let .failed(endpoint, _, _, _): return endpoint
        }
    }

    /// Event name, using the exact strings Android's `net-telemetry-hilt` bridge emits. Kept
    /// here (rather than in the bridge) so there is one source of truth for the cross-platform
    /// name and the two platforms cannot drift apart silently.
    public var name: String {
        switch self {
        case .opened: return "ws_opened"
        case .reconnecting: return "ws_reconnecting"
        case .closed: return "ws_closed"
        case .failed: return "ws_failed"
        }
    }
}

/// Endpoint labelling for sockets.
///
/// `host + path`, **never the query**: an auth token can legitimately live in the query string
/// (Android's `TokenPlacement.QueryParameter`), and shipping the full URL into an analytics
/// backend is shipping a credential into an analytics backend. Same reasoning (and same shape)
/// as `HttpRequest.routeTemplate`, which keeps per-endpoint metric cardinality bounded.
public enum WebSocketMetrics {
    public static func endpointLabel(for url: URL) -> String {
        let host = url.host ?? ""
        return host + url.path(percentEncoded: true)
    }
}

/// Adapter so a host can pass a closure instead of declaring a type (mirrors
/// `ClosureNetworkMetricsSink`).
public final class ClosureWebSocketMetricsSink: WebSocketMetricsSink {
    private let handler: (WebSocketMetricEvent) -> Void

    public init(_ handler: @escaping (WebSocketMetricEvent) -> Void) {
        self.handler = handler
    }

    public func onWebSocketEvent(_ event: WebSocketMetricEvent) {
        handler(event)
    }
}

/// Collects events in memory — tests and debug tooling only. Not shipped as the default sink:
/// keeping every event of a long-lived socket forever is a leak nobody would notice.
public final class RecordingWebSocketMetricsSink: WebSocketMetricsSink {
    private let lock = NSLock()
    private var storage: [WebSocketMetricEvent] = []

    public init() {}

    public func onWebSocketEvent(_ event: WebSocketMetricEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    public var recorded: [WebSocketMetricEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    public func reset() {
        lock.lock()
        storage = []
        lock.unlock()
    }
}

/// Per-session message accounting, shared by the raw and the managed connections.
///
/// Bytes are the UTF-8 length for text and `Data.count` for binary — the only definition that
/// holds on the wire for both frame types without touching `URLSessionWebSocketTask` internals.
struct WebSocketSessionCounters: Equatable {
    var messagesIn: Int64 = 0
    var messagesOut: Int64 = 0
    var bytesIn: Int64 = 0
    var bytesOut: Int64 = 0

    mutating func recordInbound(_ message: WebSocketMessage) {
        messagesIn += 1
        bytesIn += Int64(message.metricByteCount)
    }

    mutating func recordOutbound(_ message: WebSocketMessage) {
        messagesOut += 1
        bytesOut += Int64(message.metricByteCount)
    }
}

extension WebSocketMessage {
    /// Payload size as it would be counted on the wire.
    public var metricByteCount: Int {
        switch self {
        case let .text(value): return value.utf8.count
        case let .binary(value): return value.count
        }
    }
}

/// Wall-clock milliseconds. Internal: the raw connection needs it, and it must be the same
/// source of truth as the managed connection's injectable default so the two agree on
/// `sessionMillis`.
enum WebSocketClock {
    static func millis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}

/// The only failure `ManagedWebSocketConnection.send` raises itself: there is no live session
/// to write into. Kept separate from `AppError` on purpose — "not connected" is a socket state,
/// not a transport classification, and folding it into `AppError.unknown` would make it
/// indistinguishable from a real network failure at every call site.
public enum WebSocketConnectionError: Error, Equatable {
    case notConnected
}
