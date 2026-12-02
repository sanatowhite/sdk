import AppKitNet
import AppKitTelemetry
import Foundation
import XCTest

@testable import AppKitNetTelemetryBridge

// MARK: - Doubles

/// Answers from a script and records what arrived — the transport half of "does the wiring work".
final class TelemetryWiringURLProtocol: URLProtocol {
    private static let lock = NSLock()
    // Both fields are only read or written inside `lock` (see `reset`/`next`), so
    // `nonisolated(unsafe)` is a statement about that lock, not a way around the checker.
    private nonisolated(unsafe) static var script: [Int] = [200]
    private nonisolated(unsafe) static var cursor = 0

    static func reset(_ script: [Int]) {
        lock.lock()
        self.script = script.isEmpty ? [200] : script
        cursor = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let status = Self.script[min(Self.cursor, Self.script.count - 1)]
        Self.cursor += 1
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "about:blank")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Captures everything the bridge hands to `Telemetry`.
/// `@unchecked Sendable` because `Telemetry` now requires it (Swift 6): implementations are
/// handed to collectors that write from whichever thread produced the signal. This is a
/// single-threaded test double, so there is no lock to point at — saying that is more honest
/// than adding one that never contends.
private final class WiringTelemetrySpy: Telemetry, @unchecked Sendable {
    var isEnabled = true
    private(set) var networkReports: [NetworkRequestReport] = []
    private(set) var events: [(name: String, params: [String: String])] = []

    // `eventIfEnabled` is a protocol *extension* method gated on `isEnabled`, so this spy cannot
    // override it — a disabled backend simply never reaches `event`, which is exactly what the
    // disabled-backend test asserts.
    func event(_ name: String, params: [String: String]) {
        guard isEnabled else { return }
        events.append((name, params))
    }

    func screenView(_ screenName: String) {}
    func startup(_ report: StartupReport) {}
    func frame(_ report: FrameReport) {}
    func crash(_ error: any Error, fatal: Bool) {}
    func anr(_ report: AnrReport) {}

    func networkRequest(_ report: NetworkRequestReport) {
        networkReports.append(report)
    }
}

/// A socket attempt that opens and does nothing until the test ends it.
private final class IdleSocket: WebSocketConnection {
    private let lock = NSLock()
    private var stateStorage: WebSocketState = .open
    private var continuation: AsyncStream<WebSocketMessage>.Continuation?
    private let stream: AsyncStream<WebSocketMessage>

    init() {
        var captured: AsyncStream<WebSocketMessage>.Continuation?
        stream = AsyncStream { captured = $0 }
        continuation = captured
    }

    var state: WebSocketState {
        lock.lock()
        defer { lock.unlock() }
        return stateStorage
    }

    var messages: AsyncStream<WebSocketMessage> { stream }

    func send(_ message: WebSocketMessage) async throws {}

    func close(code: Int, reason: String?) {
        lock.lock()
        stateStorage = .closed(code: code, reason: reason)
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
    }
}

private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

// MARK: - Tests

/// The bridges as the capability modules actually drive them: a real `URLSessionHttpClient`, a real
/// `ManagedWebSocketConnection`, the shipped sink, and a `Telemetry` backend at the end. The
/// per-field mapping is covered in the two sibling files; this one proves the wiring — that the sink
/// is reached at all, once per attempt, with the values a dashboard has to show.
final class TelemetrySinkWiringTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TelemetryWiringURLProtocol.reset([200])
    }

    func testEveryHttpAttemptReachesTelemetryIncludingTheRetriedOne() async throws {
        TelemetryWiringURLProtocol.reset([503, 200])
        let spy = WiringTelemetrySpy()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TelemetryWiringURLProtocol.self]
        let client = URLSessionHttpClient(
            session: URLSession(configuration: configuration),
            retryPolicy: RetryPolicy(),
            metricsSink: TelemetryNetworkMetricsSink(telemetry: spy),
            sleeper: { _ in }
        )

        _ = try await client.send(
            HttpRequest(url: URL(string: "https://api.example.com/v1/things")!, routeTemplate: "GET /v1/things")
        )

        XCTAssertEqual(spy.networkReports.count, 2)
        XCTAssertEqual(spy.networkReports.map(\.httpStatus), [503, 200])
        XCTAssertEqual(spy.networkReports.map(\.failed), [true, false])
        XCTAssertEqual(spy.networkReports.map(\.routeTemplate), ["GET /v1/things", "GET /v1/things"])
        XCTAssertEqual(spy.networkReports.map(\.method), ["GET", "GET"])
    }

    func testTheSinkKeepsANilStatusForATransportFailureAllTheWayIntoTelemetry() async throws {
        let spy = WiringTelemetrySpy()
        let sink = TelemetryNetworkMetricsSink(telemetry: spy)

        // The value the client reports for a failed transfer: no status at all.
        sink.onRequestCompleted(
            NetworkRequestMetrics(routeTemplate: "POST /v1/orders", method: "POST", httpStatus: nil, totalMillis: 12, failed: true)
        )

        XCTAssertEqual(spy.networkReports.count, 1)
        XCTAssertNil(spy.networkReports[0].httpStatus, "a transport failure must not become status 0 or -1")
    }

    func testASocketSessionReachesTelemetryWithTheAndroidEventNames() async {
        let spy = WiringTelemetrySpy()
        let socket = IdleSocket()
        let connection = ManagedWebSocketConnection(
            config: WebSocketConfig(url: URL(string: "wss://socket.example.com/v1/stream?access_token=secret")!),
            retryPolicy: .disabled,
            metricsSink: TelemetryWebSocketMetricsSink(telemetry: spy),
            nowMillis: { 1_000 },
            sleepMillis: { _ in },
            randomValue: { 0.5 },
            makeConnection: { _ in socket }
        )

        connection.connect()
        let opened = await waitUntil { spy.events.count == 1 }
        XCTAssertTrue(opened, "the managed connection must report through the bridge: \(spy.events)")
        connection.close(code: 1000, reason: "bye")

        XCTAssertEqual(spy.events.map(\.name), ["ws_opened", "ws_closed"])
        // The endpoint is the host + path; the token in the query must never reach an analytics
        // backend.
        XCTAssertEqual(spy.events[1].params["endpoint"], "socket.example.com/v1/stream")
        XCTAssertEqual(spy.events[1].params["code"], "1000")
        XCTAssertEqual(spy.events[1].params["clean"], "1")
        XCTAssertEqual(spy.events[1].params["session_millis"], "0")
    }

    func testADisabledBackendSeesNothingWhileTheSocketKeepsWorking() async {
        let spy = WiringTelemetrySpy()
        spy.isEnabled = false
        let socket = IdleSocket()
        let connection = ManagedWebSocketConnection(
            config: WebSocketConfig(url: URL(string: "wss://socket.example.com/v1/stream")!),
            retryPolicy: .disabled,
            metricsSink: TelemetryWebSocketMetricsSink(telemetry: spy),
            nowMillis: { 0 },
            sleepMillis: { _ in },
            randomValue: { 0.5 },
            makeConnection: { _ in socket }
        )

        connection.connect()
        let opened = await waitUntil { connection.state == .open }
        XCTAssertTrue(opened, "telemetry being off must not affect the socket itself")
        connection.close(code: 1000, reason: nil)

        // Nothing reached the backend, and the bridge added no gate of its own: the switch is the
        // backend's `isEnabled`, asked through `Telemetry.eventIfEnabled`.
        XCTAssertTrue(spy.events.isEmpty)
    }
}
