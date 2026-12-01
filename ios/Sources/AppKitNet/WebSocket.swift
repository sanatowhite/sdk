import Foundation

public enum WebSocketMessage: Equatable {
    case text(String)
    case binary(Data)
}

public enum WebSocketState: Equatable {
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

public struct WebSocketConfig {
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

    public init(session: URLSession, tokenProvider: WebSocketTokenProvider? = nil) {
        self.session = session
        self.tokenProvider = tokenProvider
    }

    public func makeConnection(_ config: WebSocketConfig) async throws -> WebSocketConnection {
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
        let connection = URLSessionWebSocketConnection(task: task)
        connection.start()
        return connection
    }
}

final class URLSessionWebSocketConnection: WebSocketConnection {
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var stateStorage: WebSocketState = .connecting
    private var continuation: AsyncStream<WebSocketMessage>.Continuation?
    private let stream: AsyncStream<WebSocketMessage>

    init(task: URLSessionWebSocketTask) {
        self.task = task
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
        task.resume()
        setState(.open)
        receiveNext()
    }

    func send(_ message: WebSocketMessage) async throws {
        let taskMessage: URLSessionWebSocketTask.Message
        switch message {
        case let .text(value): taskMessage = .string(value)
        case let .binary(value): taskMessage = .data(value)
        }
        try await task.send(taskMessage)
    }

    func close(code: Int, reason: String?) {
        setState(.closed(code: code, reason: reason))
        continuation?.finish()
        continuation = nil
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason.map { Data($0.utf8) })
    }

    private func receiveNext() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(message):
                switch message {
                case let .string(value): self.continuation?.yield(.text(value))
                case let .data(value): self.continuation?.yield(.binary(value))
                @unknown default: break
                }
                self.receiveNext()
            case let .failure(error):
                let code = (error as NSError).code
                self.setState(.closed(code: code, reason: error.localizedDescription))
                self.continuation?.finish()
                self.continuation = nil
            }
        }
    }

    private func setState(_ state: WebSocketState) {
        lock.lock()
        stateStorage = state
        lock.unlock()
    }
}
