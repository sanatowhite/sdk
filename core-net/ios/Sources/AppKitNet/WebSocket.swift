import Foundation

public enum WebSocketMessage: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

public enum WebSocketState: Equatable, Sendable {
    case connecting
    case open
    case closing
    /// Terminal. `code` follows RFC 6455 (`1000` normal closure).
    case closed(code: Int, reason: String?)
}

/// A live socket.
///
/// `URLSessionWebSocketTask` is a `Sendable`-hostile, callback-based API; this protocol gives
/// consumers an `AsyncStream` and a `close()` instead, which is the only shape a SwiftUI
/// view model can hold without leaking the task.
public protocol WebSocketConnection: AnyObject {
    var state: WebSocketState { get }
    var messages: AsyncStream<WebSocketMessage> { get }
    func send(_ message: WebSocketMessage) async throws
    func close(code: Int, reason: String?)
}

/// Supplies a bearer token for the socket handshake.
///
/// Separate from `AppKitAuth` on purpose — the same "own your sink" rule as
/// `NetworkMetricsSink`: `AppKitNet` must not depend on `AppKitAuth`. The bridge lives in the
/// composition root (Android does the same with the `auth-net-hilt` module).
public protocol WebSocketTokenProvider: AnyObject {
    func token() async throws -> String
}

public struct WebSocketConfig: Sendable {
    public var url: URL
    public var headers: [String: String]
    public var subprotocols: [String]

    public init(url: URL, headers: [String: String] = [:], subprotocols: [String] = []) {
        self.url = url
        self.headers = headers
        self.subprotocols = subprotocols
    }
}

/// Builds `URLSessionWebSocketTask`s.
///
/// Uses the long-lived `URLSession` (no resource timeout) because a socket is, by
/// definition, a connection that outlives any request timeout. Mirrors ADR 0012's
/// derive-don't-mutate rule for the Android factory.
public final class WebSocketFactory {
    private let session: URLSession
    private let tokenProvider: WebSocketTokenProvider?
    private let metricsSink: WebSocketMetricsSink?
    private let retryPolicy: WebSocketRetryPolicy

    /// - Parameters:
    ///   - tokenProvider: supplies the handshake credential.
    ///   - metricsSink: where socket lifecycle telemetry goes. `nil` (the default) keeps every
    ///     call site byte-for-byte identical to before this parameter existed — the same
    ///     additive-seam rule as `URLSessionHttpClient.init(requestInterceptor:)`.
    ///   - retryPolicy: used only by `makeManagedConnection`; `makeConnection` never retries.
    public init(
        session: URLSession,
        tokenProvider: WebSocketTokenProvider? = nil,
        metricsSink: WebSocketMetricsSink? = nil,
        retryPolicy: WebSocketRetryPolicy = WebSocketRetryPolicy()
    ) {
        self.session = session
        self.tokenProvider = tokenProvider
        self.metricsSink = metricsSink
        self.retryPolicy = retryPolicy
    }

    /// One attempt, no retry. Behaviour is unchanged for callers that pass no sink; with a sink
    /// the returned connection reports `opened` on start and exactly one of `closed`/`failed`
    /// when it ends.
    public func makeConnection(_ config: WebSocketConfig) async throws -> WebSocketConnection {
        try await makeRawConnection(config, metricsSink: metricsSink)
    }

    /// A connection that owns its retry loop and reports the whole lifecycle (including
    /// `reconnecting`) to the sink. Non-throwing by design: a failed *attempt* is a metric
    /// (`ws_failed`), not a throwing factory — the caller of `makeConnection` gets the failure
    /// synchronously, the caller of this method gets a connection that keeps trying.
    public func makeManagedConnection(_ config: WebSocketConfig) -> WebSocketConnection {
        ManagedWebSocketConnection(
            config: config,
            retryPolicy: retryPolicy,
            metricsSink: metricsSink,
            makeConnection: { [self] config in
                // Attempts are built sink-free on purpose: the managed connection owns the
                // lifecycle reporting, and a nested sink would report one failure twice.
                try await makeRawConnection(config, metricsSink: nil)
            }
        )
    }

    private func makeRawConnection(
        _ config: WebSocketConfig,
        metricsSink: WebSocketMetricsSink?
    ) async throws -> WebSocketConnection {
        var request = URLRequest(url: config.url)
        for (key, value) in config.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let tokenProvider {
            let token = try await tokenProvider.token()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        // `URLSessionWebSocketTask` doesn't take `Sec-WebSocket-Protocol` from the request; it
        // must be listed in the session configuration, so subprotocol negotiation is only
        // honoured when the factory was built with a matching configuration.
        let task = session.webSocketTask(with: request)
        let connection = URLSessionWebSocketConnection(task: task, metricsSink: metricsSink)
        connection.start()
        return connection
    }
}

/// `@unchecked Sendable`: every stored property is either immutable (`task`, `metricsSink`,
/// `endpoint`, `stream`) or mutated only with `lock` held (`stateStorage`, `continuation`,
/// `counters`, `sessionStartedAtMillis`, `terminalReported`). `URLSessionWebSocketTask` is
/// documented thread-safe and `URLSession.receive`'s completion is delivered serially per task, so
/// the receive chain is single-threaded on the session's delegate queue.
final class URLSessionWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let metricsSink: WebSocketMetricsSink?
    private let endpoint: String
    private let lock = NSLock()
    private var stateStorage: WebSocketState = .connecting
    private var continuation: AsyncStream<WebSocketMessage>.Continuation?
    private let stream: AsyncStream<WebSocketMessage>
    private var counters = WebSocketSessionCounters()
    private var sessionStartedAtMillis: Int64 = 0
    /// Latched the first time this connection reports a terminal event, so an end that reaches
    /// both `close()` and `receive`'s failure callback is counted once.
    private var terminalReported = false

    /// `continuation` is touched from three different threads — the host's (`close()`), the
    /// URLSession delegate queue (a delivered message) and the failure path on that same queue —
    /// so it is read and written only inside `lock`, exactly like `stateStorage`. Leaving it
    /// unguarded makes a `close()` racing a delivery two unsynchronised writes to the same ARC
    /// reference: an over-release or a leak, both non-deterministic. the same ARC
    /// reference.
    private func finishContinuation() {
        lock.lock()
        let captured = continuation
        continuation = nil
        lock.unlock()
        captured?.finish()
    }

    private func yieldToStream(_ message: WebSocketMessage) {
        lock.lock()
        let captured = continuation
        lock.unlock()
        captured?.yield(message)
    }

    init(task: URLSessionWebSocketTask, metricsSink: WebSocketMetricsSink? = nil) {
        self.task = task
        self.metricsSink = metricsSink
        self.endpoint = task.originalRequest?.url.map(WebSocketMetrics.endpointLabel(for:)) ?? "unknown"
        var captured: AsyncStream<WebSocketMessage>.Continuation?
        self.stream = AsyncStream { continuation in
            captured = continuation
        }
        self.continuation = captured
    }

    var state: WebSocketState {
        lock.lock()
        defer { lock.unlock() }
        return stateStorage
    }

    var messages: AsyncStream<WebSocketMessage> { stream }

    func start() {
        let startedAt = WebSocketClock.millis()
        task.resume()
        lock.lock()
        stateStorage = .open
        sessionStartedAtMillis = startedAt
        terminalReported = false
        lock.unlock()
        // `URLSessionWebSocketTask` has no handshake callback, so this is a *lower bound* on the
        // handshake: it measures everything up to `resume()` returning, and excludes the network
        // RTT the platform never exposes. Reported anyway because `attempt` and the endpoint are
        // the fields that matter; a fabricated RTT would be worse than an honest lower bound.
        metricsSink?.onWebSocketEvent(
            .opened(
                endpoint: endpoint,
                handshakeMillis: max(0, WebSocketClock.millis() - startedAt),
                attempt: 0
            )
        )
        receiveNext()
    }

    func send(_ message: WebSocketMessage) async throws {
        let taskMessage: URLSessionWebSocketTask.Message
        switch message {
        case let .text(value): taskMessage = .string(value)
        case let .binary(value): taskMessage = .data(value)
        }
        try await task.send(taskMessage)
        countOutbound(message)
    }

    func close(code: Int, reason: String?) {
        let event = takeTerminalEvent(
            state: .closed(code: code, reason: reason),
            event: { sessionMillis, counters in
                .closed(
                    endpoint: endpoint,
                    code: code,
                    sessionMillis: sessionMillis,
                    messagesIn: counters.messagesIn,
                    messagesOut: counters.messagesOut,
                    bytesIn: counters.bytesIn,
                    bytesOut: counters.bytesOut,
                    clean: code == 1000
                )
            }
        )
        finishContinuation()
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason.map { Data($0.utf8) })
        emit(event)
    }

    private func receiveNext() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(message):
                switch message {
                case let .string(value):
                    self.countInbound(.text(value))
                    self.yieldToStream(.text(value))
                case let .data(value):
                    self.countInbound(.binary(value))
                    self.yieldToStream(.binary(value))
                @unknown default: break
                }
                self.receiveNext()
            case let .failure(error):
                let code = (error as NSError).code
                // A peer close and a transport failure are indistinguishable here —
                // `URLSessionWebSocketTask` never surfaces the peer's RFC 6455 close code through
                // `receive`. So this is reported as `failed`, not as `closed(clean: false)`:
                // claiming a close code we were never told would be inventing data.
                let event = self.takeTerminalEvent(
                    state: .closed(code: code, reason: error.localizedDescription),
                    event: { sessionMillis, _ in
                        .failed(
                            endpoint: self.endpoint,
                            reason: error.localizedDescription,
                            sessionMillis: sessionMillis,
                            attempt: 0
                        )
                    }
                )
                self.finishContinuation()
                self.emit(event)
            }
        }
    }

    private func countInbound(_ message: WebSocketMessage) {
        lock.lock()
        counters.recordInbound(message)
        lock.unlock()
    }

    private func countOutbound(_ message: WebSocketMessage) {
        lock.lock()
        counters.recordOutbound(message)
        lock.unlock()
    }

    /// Single-use: the first caller wins and later ones get `nil`, so a connection reports at
    /// most one terminal event even when `close()` races a receive failure.
    private func takeTerminalEvent(
        state: WebSocketState,
        event: (_ sessionMillis: Int64, _ counters: WebSocketSessionCounters) -> WebSocketMetricEvent
    ) -> WebSocketMetricEvent? {
        lock.lock()
        defer { lock.unlock() }
        stateStorage = state
        guard !terminalReported else { return nil }
        terminalReported = true
        let sessionMillis = max(0, WebSocketClock.millis() - sessionStartedAtMillis)
        return event(sessionMillis, counters)
    }

    private func emit(_ event: WebSocketMetricEvent?) {
        guard let event else { return }
        metricsSink?.onWebSocketEvent(event)
    }
}
