import Foundation
import XCTest

#if canImport(Network)
import Network
#endif

@testable import AppKitNet

#if canImport(Network)

// MARK: - Loopback server

/// A tiny HTTP/1.1 responder on `127.0.0.1`, one connection per request.
///
/// Why this exists at all — `URLProtocol` stubs prove what the client *decided*; only a real socket
/// proves the decision survives the trip: that a header is actually written on the wire, that a
/// retry is really a second connection, that a timeout is the platform's timeout and not a value
/// someone computed. Everything here is bound to loopback with an OS-assigned port, so it cannot
/// collide with anything else on the machine and never leaves the host.
/// `@unchecked Sendable` because `NWListener`'s handlers are `@Sendable` closures that capture
/// this server (`stateUpdateHandler`/`newConnectionHandler`). Every mutable field — `script`,
/// `cursor`, `requestsStorage`, `connections`, `ready` — is only read or written inside `lock`;
/// `listener` and `queue` are `let`. The handlers run on `queue`, which is serial, so even the
/// unlocked `listener.port` read is on a single thread.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    enum Response {
        case reply(status: Int, headers: [String: String] = [:], body: String)
        /// A `302` to the **same listener under a different host string** (`localhost` instead of
        /// `127.0.0.1`), path included. Same machine, different host — which is exactly the
        /// cross-origin shape a test can build without knowing the OS-assigned port up front.
        /// A followed hop lands on this server again, so "was it followed" is `requests.count`.
        case redirectToLocalhostAlias(path: String)
        /// Accept the connection and never answer: the client's own timeout must fire.
        case never
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "io.sanato.appkit.tests.loopback-http")
    private let lock = NSLock()
    private var script: [Response]
    private var cursor = 0
    private var requestsStorage: [Request] = []
    private var connections: [NWConnection] = []
    private var ready = false

    init(script: [Response]) throws {
        self.script = script.isEmpty ? [.reply(status: 200, body: "")] : script
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return requestsStorage
    }

    /// Starts listening and returns the URL to talk to, only once the listener is `.ready` — no
    /// sleep, no "probably up by now".
    func start() async throws -> URL {
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            let latch = OnceLatch()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let self, let port = self.listener.port, latch.claim() else { return }
                    continuation.resume(returning: port)
                case let .failed(error):
                    guard latch.claim() else { return }
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.hold(connection)
                connection.start(queue: self.queue)
                self.receive(on: connection, buffer: Data())
            }
            listener.start(queue: queue)
        }
        ready = true
        return URL(string: "http://127.0.0.1:\(port.rawValue)")!
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let connections = self.connections
        self.connections = []
        lock.unlock()
        for connection in connections { connection.cancel() }
    }

    private func hold(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }

            if let request = Self.parse(buffer) {
                self.respond(to: connection, request: request)
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: buffer)
        }
    }

    private func respond(to connection: NWConnection, request: Request) {
        lock.lock()
        let response = script[min(cursor, script.count - 1)]
        cursor += 1
        requestsStorage.append(request)
        lock.unlock()

        switch response {
        case .never:
            break
        case let .redirectToLocalhostAlias(path):
            let host = request.headers.first { $0.key.caseInsensitiveCompare("Host") == .orderedSame }?.value
            let port = host?.split(separator: ":").last.map(String.init) ?? "80"
            let location = "http://localhost:\(port)\(path)"
            send(
                to: connection,
                head: "HTTP/1.1 302 Found\r\nContent-Length: 0\r\nConnection: close\r\nLocation: \(location)\r\n\r\n"
            )
        case let .reply(status, headers, body):
            var head = "HTTP/1.1 \(status) Status\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n"
            for (key, value) in headers {
                head += "\(key): \(value)\r\n"
            }
            head += "\r\n"
            send(to: connection, head: head + body)
        }
    }

    private func send(to connection: NWConnection, head: String) {
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Returns a complete request once the header block (and its declared body) has arrived.
    private static func parse(_ buffer: Data) -> Request? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else { return nil }
        let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon])
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let bodyStart = headerEnd.upperBound
        let declared = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }
            .flatMap { Int($0.value) } ?? 0
        let body = buffer[bodyStart...]
        guard body.count >= declared else { return nil }

        return Request(
            method: String(requestLine[0]),
            path: String(requestLine[1]),
            headers: headers,
            body: Data(body.prefix(declared))
        )
    }
}

/// First-caller-wins latch, so a state handler that fires twice cannot resume a continuation twice.
/// Lock-guarded, and captured by the same `@Sendable` state handler — hence the conformance.
private final class OnceLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

// MARK: - Tests

/// Real `URLSession` against a real socket on loopback.
///
/// Deliberately modest: four assertions that a stub cannot make (headers and body on the wire, a
/// retry being a second TCP connection, a timeout being the platform's), and nothing that depends on
/// how fast the machine is. Ports are OS-assigned and bound to loopback, so parallel test processes
/// cannot collide, and every connection is cancelled in `tearDown`.
final class LocalHTTPRoundTripTests: XCTestCase {
    private var server: LoopbackHTTPServer?

    override func tearDown() {
        server?.stop()
        server = nil
        super.tearDown()
    }

    func testARealRoundTripDecodesTheBody() async throws {
        let server = try await makeServer([.reply(status: 200, headers: ["Content-Type": "application/json"], body: #"{"id":7}"#)])
        struct Payload: Decodable, Equatable { let id: Int }

        let payload = try await makeClient().request(
            HttpRequest(url: server.appending(path: "v1/things/7"), routeTemplate: "GET /v1/things/{id}"),
            as: Payload.self
        )

        XCTAssertEqual(payload, Payload(id: 7))
        let recorded = server.requests
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].method, "GET")
        XCTAssertEqual(recorded[0].path, "/v1/things/7")
    }

    func testHeadersAndBodyAreActuallyWrittenOnTheWire() async throws {
        let server = try await makeServer([.reply(status: 201, body: "created")])
        var request = HttpRequest(
            url: server.appending(path: "v1/orders"),
            method: .post,
            headers: ["X-Trace": "trace-42", "Content-Type": "application/json"],
            body: Data(#"{"sku":"plaud"}"#.utf8)
        )
        request.routeTemplate = "POST /v1/orders"

        _ = try await makeClient().send(request)

        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.headers["X-Trace"], "trace-42")
        XCTAssertEqual(sent.headers["Content-Type"], "application/json")
        XCTAssertEqual(String(decoding: sent.body, as: UTF8.self), #"{"sku":"plaud"}"#)
    }

    func testAServerErrorIsRetriedOverASecondConnection() async throws {
        let server = try await makeServer([
            .reply(status: 500, body: "boom"),
            .reply(status: 200, body: #"{"id":8}"#),
        ])
        struct Payload: Decodable, Equatable { let id: Int }

        let payload = try await makeClient().request(
            HttpRequest(url: server.appending(path: "v1/things/8")),
            as: Payload.self
        )

        XCTAssertEqual(payload, Payload(id: 8))
        // Two connections, not one request retried inside the same stream.
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertTrue(server.requests.allSatisfy { $0.method == "GET" })
    }

    func testATimeoutIsThePlatformsTimeout() async throws {
        let server = try await makeServer([.never])

        do {
            _ = try await makeClient().send(
                // Short, but two orders of magnitude above a loopback round trip: this fails only
                // if the timeout genuinely does not fire.
                HttpRequest(url: server.appending(path: "v1/slow"), timeout: 0.3)
            )
            XCTFail("expected a timeout")
        } catch let error as AppError {
            XCTAssertEqual(error.kind, .timeout)
        } catch {
            XCTFail("expected AppError.timeout, got \(error)")
        }
        XCTAssertEqual(server.requests.count, 1, "a transport failure is not replayed")
    }

    func testTheWebSocketHandshakeCarriesTheBearerToken() async throws {
        // The upgrade itself is refused (this server speaks no WebSocket protocol), which is all
        // this test needs: the request that arrived *is* the handshake, headers and all.
        let server = try await makeServer([.reply(status: 400, body: "no")])
        let session = URLSession(configuration: .ephemeral)
        let factory = WebSocketFactory(
            session: session,
            tokenProvider: StaticTokenProvider(token: "socket-token")
        )

        let connection = try await factory.makeConnection(
            WebSocketConfig(url: URL(string: "ws://127.0.0.1:\(server.port)/v1/stream?access_token=leak")!)
        )
        // `makeConnection` returns as soon as the task is resumed; the upgrade itself is still in
        // flight. Waiting for the server to actually see it is what makes this deterministic (and
        // closing first would cancel the handshake before it left the process).
        let arrived = await waitUntil { server.requests.count == 1 }
        XCTAssertTrue(arrived, "the handshake never reached the server")
        connection.close(code: 1000, reason: nil)

        let handshake = try XCTUnwrap(server.requests.first)
        // The token provider's credential really reaches the handshake, and it goes in the header —
        // the query string is what the caller's URL had, not something the SDK added.
        XCTAssertEqual(handshake.headers["Authorization"], "Bearer socket-token")
        XCTAssertEqual(handshake.path, "/v1/stream?access_token=leak")
    }

    // MARK: - Redirect policy, over a real socket

    /// `.followAny` — the default — still follows: the redirect is answered and the second
    /// request really goes out. This is the "don't tighten a working consumer" half, and it has
    /// to be here rather than on a `URLProtocol` stub, because a stub cannot deliver a redirect
    /// the way `URLSession` handles one.
    func testFollowAnyReallyFollowsARedirect() async throws {
        let server = try await makeServer([
            .reply(status: 302, headers: ["Location": "/v1/moved"], body: ""),
            .reply(status: 200, body: #"{"id":9}"#),
        ])
        struct Payload: Decodable, Equatable { let id: Int }

        let payload = try await makeClient().request(
            HttpRequest(url: server.appending(path: "v1/things/9")),
            as: Payload.self
        )

        XCTAssertEqual(payload, Payload(id: 9))
        XCTAssertEqual(server.requests.map(\.path), ["/v1/things/9", "/v1/moved"])
    }

    /// `.sameOrigin` follows a hop inside the origin, so tightening the policy does not break the
    /// ordinary "the resource moved" case.
    func testSameOriginPolicyFollowsARedirectWithinTheOrigin() async throws {
        let server = try await makeServer([
            .reply(status: 302, headers: ["Location": "/v1/moved"], body: ""),
            .reply(status: 200, body: #"{"id":10}"#),
        ])
        struct Payload: Decodable, Equatable { let id: Int }

        let payload = try await makeClient(redirectPolicy: .sameOrigin).request(
            HttpRequest(url: server.appending(path: "v1/things/10")),
            as: Payload.self
        )

        XCTAssertEqual(payload, Payload(id: 10))
        XCTAssertEqual(server.requests.map(\.path), ["/v1/things/10", "/v1/moved"])
    }

    /// `.sameOrigin` refuses an off-origin hop **before** the request is re-sent, and the `3xx`
    /// itself is what the caller gets (`Location` included, so the decision is inspectable).
    ///
    /// `localhost` vs `127.0.0.1` is the cross-origin signal here: same machine, different host
    /// string, which is exactly what the rule compares — and the alias routes back to this same
    /// listener, so "was the hop followed" is a real observation (`requests.count`), not a guess
    /// about DNS.
    func testSameOriginPolicyRefusesAnOffOriginRedirect() async throws {
        let server = try await makeServer([.redirectToLocalhostAlias(path: "/v1/collect")])

        let response = try await makeClient(redirectPolicy: .sameOrigin)
            .sendAcceptingHTTPErrors(HttpRequest(url: server.appending(path: "v1/things/11")))

        XCTAssertEqual(response.status, 302)
        let location = try XCTUnwrap(response.header("Location"))
        XCTAssertTrue(location.hasPrefix("http://localhost:"), location)
        XCTAssertEqual(
            server.requests.map(\.path),
            ["/v1/things/11"],
            "the request — headers included — must never be re-sent to the host `Location` named"
        )
    }

    /// The same off-origin hop under the default policy *is* followed, which is what makes the
    /// refusal above a tightening rather than a change of behaviour for everyone.
    func testFollowAnyFollowsTheSameOffOriginHop() async throws {
        let server = try await makeServer([
            .redirectToLocalhostAlias(path: "/v1/collect"),
            .reply(status: 200, body: "collected"),
        ])

        let response = try await makeClient().send(HttpRequest(url: server.appending(path: "v1/things/12")))

        XCTAssertEqual(response.bodyString, "collected")
        XCTAssertEqual(server.requests.map(\.path), ["/v1/things/12", "/v1/collect"])
    }

    // MARK: - Helpers

    private func makeClient(redirectPolicy: HTTPRedirectPolicy = .followAny) -> URLSessionHttpClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.waitsForConnectivity = false
        return URLSessionHttpClient(
            session: URLSession(configuration: configuration),
            retryPolicy: RetryPolicy(),
            redirectPolicy: redirectPolicy,
            sleeper: { _ in }
        )
    }

    private func makeServer(_ script: [LoopbackHTTPServer.Response]) async throws -> ServingURL {
        let server = try LoopbackHTTPServer(script: script)
        self.server = server
        let base = try await server.start()
        return ServingURL(server: server, base: base)
    }

    /// The server plus the base URL it is listening on, so a test can build paths off it.
    private final class ServingURL {
        let server: LoopbackHTTPServer
        private let base: URL

        init(server: LoopbackHTTPServer, base: URL) {
            self.server = server
            self.base = base
        }

        var requests: [LoopbackHTTPServer.Request] { server.requests }
        var port: UInt16 { UInt16(base.port ?? 0) }

        func appending(path: String) -> URL {
            base.appending(path: path)
        }
    }
}

private final class StaticTokenProvider: WebSocketTokenProvider {
    private let stored: String

    init(token: String) {
        self.stored = token
    }

    func token() async throws -> String { stored }
}

/// Bounded poll for "the server has seen it by now". Used only for events that cross a thread
/// boundary (a socket being accepted); every assertion it guards is about something that has
/// already happened, so the timeout only decides how a *failure* is reported.
private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

#endif
