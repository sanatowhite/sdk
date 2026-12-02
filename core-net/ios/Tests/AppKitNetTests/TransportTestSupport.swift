import Foundation

@testable import AppKitNet

// MARK: - Scripted transport

/// A `URLProtocol` that answers from a script and records every request that actually reached the
/// transport.
///
/// The transport behaviour (`RetryInterceptor` decisions, `Retry-After` handling, metrics, timeout
/// override) is only provable end to end: "did the second request really go out, and with what
/// delay" is a question about `URLSession`, not about a decision function. Answering it through a
/// stub keeps the test off the network while still exercising the real `URLSessionHttpClient` code
/// path. `URLProtocol` is the only injection point `URLSession` offers for that.
///
/// The script is consumed in order and its **last** entry repeats, so an unexpected extra request
/// produces an answer (and shows up as a length mismatch on `invocations`) instead of hanging.
/// The static state is shared, so every test's `setUp` must call `reset`.
final class ScriptedURLProtocol: URLProtocol {
    enum Reply {
        case status(Int, headers: [String: String] = [:], body: String = "")
        /// The transport itself fails — a timeout, a dropped connection, a TLS failure.
        case failure(URLError.Code)
        /// Never answers. For the tests that must act while a request is genuinely in flight
        /// (cancellation, timeout); leaving it unanswered is what makes them deterministic
        /// without a sleep.
        case hang
    }

    struct Invocation {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data
        /// What `URLSessionHttpClient` set on the `URLRequest` — the observable side of
        /// `HttpRequest.timeout`.
        let timeoutInterval: TimeInterval
    }

    private static let lock = NSLock()
    // `nonisolated(unsafe)` on the four below, and the guarantee is the `lock` right above:
    // every read and every write of these runs inside `lock.lock()`/`unlock()`, in `reset`,
    // `next`, `invocations` and `waitForArrival`. Swift 6 requires a global `var` to say this
    // out loud; there is nothing here to restructure into an actor without making the test
    // bodies async for no benefit.
    private nonisolated(unsafe) static var script: [Reply] = [.status(200)]
    private nonisolated(unsafe) static var cursor = 0
    private nonisolated(unsafe) static var storage: [Invocation] = []
    private nonisolated(unsafe) static var arrival = Signal()

    static func reset(_ script: [Reply]) {
        lock.lock()
        self.script = script.isEmpty ? [.status(200)] : script
        cursor = 0
        storage = []
        arrival = Signal()
        lock.unlock()
    }

    static var invocations: [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// Fires when the first request reaches the transport — the deterministic "this request is in
    /// flight now" signal, instead of a sleep that guesses.
    static var firstArrival: Signal {
        lock.lock()
        defer { lock.unlock() }
        return arrival
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = Self.record(request)
        switch reply {
        case let .status(code, headers, body):
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "about:blank")!,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .hang:
            // Deliberately nothing: the request stays pending until the test cancels or times out.
            break
        }
    }

    override func stopLoading() {}

    private static func record(_ request: URLRequest) -> Reply {
        lock.lock()
        let reply = script[min(cursor, script.count - 1)]
        cursor += 1
        storage.append(
            Invocation(
                method: request.httpMethod ?? "GET",
                url: request.url ?? URL(string: "about:blank")!,
                headers: request.allHTTPHeaderFields ?? [:],
                body: Self.body(of: request),
                timeoutInterval: request.timeoutInterval
            )
        )
        let arrival = self.arrival
        lock.unlock()
        arrival.fire()
        return reply
    }

    /// `URLSession` hands the body to a `URLProtocol` as a stream, not as `httpBody`, so a body
    /// assertion that only reads `httpBody` would silently always pass.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// An ephemeral `URLSession` routed through `ScriptedURLProtocol`.
///
/// `timeoutIntervalForRequest` is short by default so a request the stub deliberately leaves
/// unanswered fails a test loudly instead of hanging it for a minute.
func stubSession(requestTimeout: TimeInterval = 2) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ScriptedURLProtocol.self]
    configuration.timeoutIntervalForRequest = requestTimeout
    configuration.timeoutIntervalForResource = requestTimeout
    configuration.waitsForConnectivity = false
    return URLSession(configuration: configuration)
}

// MARK: - Recording doubles

/// Records what the client asked to sleep, so backoff arithmetic is assertable without waiting.
/// `@unchecked Sendable` because a `RetryPolicy`'s `sleep` closure is `@Sendable` and this
/// recorder is what it captures. `storage` is only touched inside `lock`, so the conformance
/// is a statement about the lock rather than a way around the checker.
final class DelayRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []

    func append(_ seconds: Double) {
        lock.lock()
        storage.append(seconds)
        lock.unlock()
    }

    var delays: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// A one-shot async signal: `fire()` once, any number of `wait()`ers resume.
///
/// Used instead of `Task.sleep` whenever a test has to know "this really happened" before acting —
/// the repo's testing rule (no sleep-based timing bets).
final class Signal {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var fired = false

    func fire() {
        lock.lock()
        guard !fired else {
            lock.unlock()
            return
        }
        fired = true
        let waiters = self.waiters
        self.waiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if fired {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }
}
