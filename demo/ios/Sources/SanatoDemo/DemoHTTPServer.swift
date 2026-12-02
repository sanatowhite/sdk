import Foundation
import Network

/// A loopback HTTP/1.1 responder used by every row that would otherwise need the internet.
///
/// Bound to `127.0.0.1` on an OS-assigned port (port 0), so it cannot collide with anything on the
/// machine, never leaves the host, and needs no credentials. This is the same approach as
/// `core-net/ios/Tests/AppKitNetTests/LocalHTTPRoundTripTests.swift`; the additions here are per-path routing,
/// per-path request counters (that is how "it really retried" is proven) and a trickle mode
/// (that is how "pause really suspended the transfer" is proven).
final class DemoHTTPServer: @unchecked Sendable {
    struct Recorded {
        let method: String
        /// Path only — the query is dropped before routing, so counters are stable.
        let path: String
        let target: String
        let headers: [String: String]

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// 0 sends the body in one write. Anything else dribbles it out, `chunkDelayMillis`
        /// apart, which is what makes a mid-flight pause observable instead of a race.
        var chunkBytes = 0
        var chunkDelayMillis = 0
    }

    typealias Handler = (Recorded, Int) -> Response

    private let listener: NWListener
    private let queue = DispatchQueue(label: "io.sanato.demo.http")
    private let lock = NSLock()
    private var routes: [String: Handler] = [:]
    private var recorded: [Recorded] = []
    private var counts: [String: Int] = [:]
    private var connections: [NWConnection] = []
    private var baseURL = URL(string: "http://127.0.0.1")!
    private var trickleLog: [String] = []
    private var trickledChunks = 0
    private var trickleStartedAt: Date?
    private var trickleEndedAt: Date?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    // MARK: - Routes and observation

    func route(_ path: String, _ handler: @escaping Handler) {
        lock.lock()
        routes[path] = handler
        lock.unlock()
    }

    func url(_ path: String) -> URL {
        baseURL.appending(path: path)
    }

    /// Requests seen on `path` so far — the evidence behind "one retry", "one replay".
    func requests(_ path: String) -> [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.path == path }
    }

    func requestCount(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[path] ?? 0
    }

    /// How the trickled body actually left the process: chunk count and wall-clock window. This is
    /// what turns "the transfer was slowed down" from an assumption into a measurement.
    func requestLog() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return trickleLog
    }

    func trickleStats() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let start = trickleStartedAt else { return "no trickled body sent" }
        let end = trickleEndedAt ?? Date()
        let millis = Int(end.timeIntervalSince(start) * 1000)
        return "\(trickledChunks) chunks over \(millis) ms"
    }

    // MARK: - Lifecycle

    func start() async throws -> URL {
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            let latch = FirstCallWins()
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
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
        baseURL = URL(string: "http://127.0.0.1:\(port.rawValue)")!
        return baseURL
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let open = connections
        connections = []
        lock.unlock()
        for connection in open { connection.cancel() }
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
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

    private func respond(to connection: NWConnection, request: Recorded) {
        lock.lock()
        recorded.append(request)
        let ordinal = (counts[request.path] ?? 0) + 1
        counts[request.path] = ordinal
        let handler = routes[request.path]
        lock.unlock()

        guard let handler else {
            let head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let response = handler(request, ordinal)
        lock.lock()
        trickleLog.append(
            "\(request.method) \(request.path) range=\(request.header("Range") ?? "-") "
                + "status=\(response.status) len=\(response.body.count) chunk=\(response.chunkBytes)"
        )
        lock.unlock()
        var head = "HTTP/1.1 \(response.status) \(Self.reason(for: response.status))\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n"
        for (name, value) in response.headers {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"

        guard response.chunkBytes > 0 else {
            var out = Data(head.utf8)
            out.append(response.body)
            connection.send(content: out, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let body = response.body
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            self.sendChunk(
                at: 0,
                connection: connection,
                body: body,
                chunkBytes: response.chunkBytes,
                delayMillis: response.chunkDelayMillis
            )
        })
    }

    private func sendChunk(
        at offset: Int,
        connection: NWConnection,
        body: Data,
        chunkBytes: Int,
        delayMillis: Int
    ) {
        guard offset < body.count else {
            connection.cancel()
            return
        }
        let end = min(offset + chunkBytes, body.count)
        let chunk = body.subdata(in: offset..<end)
        lock.lock()
        if trickleStartedAt == nil { trickleStartedAt = Date() }
        trickledChunks += 1
        if end >= body.count { trickleEndedAt = Date() }
        lock.unlock()
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, end < body.count else {
                connection.cancel()
                return
            }
            if delayMillis > 0 {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(delayMillis)) { [weak self] in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    self.sendChunk(
                        at: end,
                        connection: connection,
                        body: body,
                        chunkBytes: chunkBytes,
                        delayMillis: delayMillis
                    )
                }
            } else {
                self.sendChunk(at: end, connection: connection, body: body, chunkBytes: chunkBytes, delayMillis: 0)
            }
        })
    }

    // MARK: - Parsing

    private static func parse(_ buffer: Data) -> Recorded? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon])] = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
        }
        let declared = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }
            .flatMap { Int($0.value) } ?? 0
        guard buffer[headerEnd.upperBound...].count >= declared else { return nil }

        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return Recorded(method: String(requestLine[0]), path: path, target: target, headers: headers)
    }

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}

/// First-caller-wins, so a state handler that fires twice cannot resume a continuation twice.
private final class FirstCallWins {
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

/// The canned bodies the routes serve. Deterministic bytes, never random.
enum DemoAssets {
    /// 1 MiB of repeating values — big enough that a pause lands mid-flight, small enough that a
    /// full transfer is a couple of seconds even while trickling.
    static let bigBody: Data = {
        var bytes = [UInt8]()
        bytes.reserveCapacity(1 << 20)
        for index in 0..<(1 << 20) {
            bytes.append(UInt8((index &* 31 &+ 7) % 251))
        }
        return Data(bytes)
    }()

    static let json = Data(#"{"id":7,"name":"plaud"}"#.utf8)
}
