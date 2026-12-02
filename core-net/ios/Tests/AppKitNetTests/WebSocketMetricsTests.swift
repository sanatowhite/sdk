import Foundation
import XCTest

@testable import AppKitNet

// MARK: - Test doubles

/// Substitutes exactly one connection attempt. `finish(_:)` is how a test says "the socket ended,
/// and this is the state it ended in" — the managed connection classifies that state, so the tests
/// can drive every branch without a socket.
private final class FakeWebSocketConnection: WebSocketConnection {
    private let lock = NSLock()
    private var stateStorage: WebSocketState
    private var continuation: AsyncStream<WebSocketMessage>.Continuation?
    private let stream: AsyncStream<WebSocketMessage>
    private(set) var sentMessages: [WebSocketMessage] = []
    private(set) var closeCalls: [Int] = []

    init(state: WebSocketState = .open) {
        self.stateStorage = state
        var captured: AsyncStream<WebSocketMessage>.Continuation?
        self.stream = AsyncStream { captured = $0 }
        self.continuation = captured
    }

    var state: WebSocketState {
        lock.lock()
        defer { lock.unlock() }
        return stateStorage
    }

    var messages: AsyncStream<WebSocketMessage> { stream }

    func send(_ message: WebSocketMessage) async throws {
        recordSend(message)
    }

    /// Sync helper: `NSLock.lock()` is unavailable from an async context, so the locking lives
    /// outside `send`.
    private func recordSend(_ message: WebSocketMessage) {
        lock.lock()
        sentMessages.append(message)
        lock.unlock()
    }

    func close(code: Int, reason: String?) {
        lock.lock()
        closeCalls.append(code)
        lock.unlock()
        finish(.closed(code: code, reason: reason))
    }

    func deliver(_ message: WebSocketMessage) {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(message)
    }

    func finish(_ state: WebSocketState) {
        lock.lock()
        stateStorage = state
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
    }
}

/// The only clock the managed connection is allowed to read in these tests.
private final class TestClock {
    private let lock = NSLock()
    private var millis: Int64

    init(_ millis: Int64) {
        self.millis = millis
    }

    var now: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return millis
    }

    func advance(to value: Int64) {
        lock.lock()
        millis = value
        lock.unlock()
    }
}

/// Each test file has its own copy of this spy (that is why the two declarations exist);
/// `@unchecked Sendable` because it is captured by `Task { for await … }`, and every field is
/// only touched inside `lock`.
private final class MessageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [WebSocketMessage] = []

    func append(_ message: WebSocketMessage) {
        lock.lock()
        storage.append(message)
        lock.unlock()
    }

    var messages: [WebSocketMessage] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private func waitUntil(
    timeout: TimeInterval = 3,
    _ condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

private let socketURL = URL(string: "wss://socket.example.com/v1/stream?access_token=secret")!
private let socketEndpoint = "socket.example.com/v1/stream"

private func makeConnection(
    sink: WebSocketMetricsSink?,
    clock: TestClock,
    policy: WebSocketRetryPolicy = WebSocketRetryPolicy(
        maxAttempts: 1,
        initialDelaySeconds: 1,
        maxDelaySeconds: 1,
        multiplier: 1,
        jitterRatio: 0,
        resetAfterConnectedSeconds: 30
    ),
    makeConnection: @escaping ManagedWebSocketConnection.ConnectionFactory
) -> ManagedWebSocketConnection {
    ManagedWebSocketConnection(
        config: WebSocketConfig(url: socketURL),
        retryPolicy: policy,
        metricsSink: sink,
        nowMillis: { clock.now },
        sleepMillis: { _ in },
        randomValue: { 0.5 },
        makeConnection: makeConnection
    )
}

// MARK: - Tests

final class WebSocketMetricsTests: XCTestCase {
    func testFailedAttemptReportsOneFailureThenOneReconnectThenGivesUp() async {
        let sink = RecordingWebSocketMetricsSink()
        let clock = TestClock(1_000)
        let connection = makeConnection(sink: sink, clock: clock) { _ in
            throw AppError.timeout(URLError(.timedOut))
        }

        connection.connect()
        let settled1 = await waitUntil { sink.recorded.count >= 3 }
        XCTAssertTrue(settled1, "expected three events, got \(sink.recorded)")

        // `maxAttempts: 1` ⇒ one retry. So: the first failure, the backoff, the second failure,
        // and then silence — no third event for "gave up" (a dashboard would count it twice).
        XCTAssertEqual(
            sink.recorded,
            [
                .failed(
                    endpoint: socketEndpoint,
                    reason: "The request timed out.",
                    sessionMillis: 0,
                    attempt: 1
                ),
                .reconnecting(
                    endpoint: socketEndpoint,
                    attempt: 1,
                    delayMillis: 1_000,
                    reason: "The request timed out."
                ),
                .failed(
                    endpoint: socketEndpoint,
                    reason: "The request timed out.",
                    sessionMillis: 0,
                    attempt: 2
                ),
            ]
        )
        // Giving up is expressed as a terminal state, not as a fifth event.
        XCTAssertEqual(connection.state, .closed(code: 1006, reason: "The request timed out."))

        // And it stays quiet afterwards.
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(sink.recorded.count, 3)
    }

    func testUserCloseReportsExactlyOneCleanClosedEventAndNeverReconnects() async throws {
        let sink = RecordingWebSocketMetricsSink()
        let clock = TestClock(1_000)
        let fake = FakeWebSocketConnection()
        let connection = makeConnection(sink: sink, clock: clock) { _ in fake }

        let box = MessageBox()
        // Capture the `AsyncStream` (Sendable) rather than `connection` (a host-implementable
        // protocol, deliberately not Sendable): the consumer only needs the stream.
        let messages = connection.messages
        let consumer = Task {
            for await message in messages { box.append(message) }
        }

        connection.connect()
        let settled2 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled2, "condition never became true: sink.recorded.count == 1")
        XCTAssertEqual(
            sink.recorded.first,
            .opened(endpoint: socketEndpoint, handshakeMillis: 0, attempt: 0)
        )

        try await connection.send(.text("hello"))
        fake.deliver(.text("hi"))
        let settled3 = await waitUntil { box.messages.count == 1 }
        XCTAssertTrue(settled3, "condition never became true: box.messages.count == 1")
        XCTAssertEqual(box.messages, [.text("hi")])

        clock.advance(to: 1_500)
        connection.close(code: 1000, reason: "bye")

        // Exactly two events: the user close claims the terminal one synchronously, and the retry
        // loop — which sees the same session end — must stay silent. That is the dedup this whole
        // type exists for.
        XCTAssertEqual(
            sink.recorded,
            [
                .opened(endpoint: socketEndpoint, handshakeMillis: 0, attempt: 0),
                .closed(
                    endpoint: socketEndpoint,
                    code: 1000,
                    sessionMillis: 500,
                    messagesIn: 1,
                    messagesOut: 1,
                    bytesIn: 2,
                    bytesOut: 5,
                    clean: true
                ),
            ]
        )
        XCTAssertEqual(connection.state, .closed(code: 1000, reason: "bye"))

        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(sink.recorded.count, 2, "a clean close must not produce a reconnect")
        consumer.cancel()
    }

    func testAbnormalSessionEndReportsOneFailureAndReconnectsWithoutADoubleTerminal() async {
        let sink = RecordingWebSocketMetricsSink()
        let clock = TestClock(1_000)
        let fake = FakeWebSocketConnection()
        let once = Once()
        let connection = makeConnection(sink: sink, clock: clock) { _ in
            if once.claim() { return fake }
            throw AppError.noConnectivity(URLError(.notConnectedToInternet))
        }

        connection.connect()
        let settled4 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled4, "condition never became true: sink.recorded.count == 1")

        // -1005 is `NSURLErrorNetworkConnectionLost`: outside RFC 6455's 1000–4999 close-code
        // range, i.e. a transport failure rather than a peer goodbye.
        clock.advance(to: 3_000)
        fake.finish(.closed(code: -1005, reason: "network connection lost"))

        let settled5 = await waitUntil { sink.recorded.count >= 4 }

        XCTAssertTrue(settled5, "condition never became true: sink.recorded.count >= 4")
        let events = sink.recorded

        XCTAssertEqual(
            events[1],
            .failed(
                endpoint: socketEndpoint,
                reason: "network connection lost",
                sessionMillis: 2_000,
                attempt: 1
            )
        )
        XCTAssertEqual(
            events[2],
            .reconnecting(
                endpoint: socketEndpoint,
                attempt: 1,
                delayMillis: 1_000,
                reason: "socket ended abnormally"
            )
        )
        XCTAssertEqual(
            events[3],
            .failed(
                endpoint: socketEndpoint,
                reason: "No network connectivity.",
                sessionMillis: 0,
                attempt: 2
            )
        )

        // The invariant: one attempt, at most one terminal event. A session that opened and then
        // died reports `failed`, never `failed` *and* `closed`.
        let terminalCount = events.filter {
            switch $0 {
            case .closed, .failed: return true
            case .opened, .reconnecting: return false
            }
        }.count
        XCTAssertEqual(terminalCount, 2, "two attempts ⇒ exactly two terminal events")
        XCTAssertEqual(events.filter { if case .closed = $0 { return true } else { return false } }.count, 0)
        XCTAssertEqual(events.filter { $0.name == "ws_closed" }.count, 0)
    }

    func testPeerCleanCloseIsTerminalAndReportedAsClosed() async {
        let sink = RecordingWebSocketMetricsSink()
        let clock = TestClock(1_000)
        let fake = FakeWebSocketConnection()
        let connection = makeConnection(sink: sink, clock: clock) { _ in fake }

        connection.connect()
        let settled6 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled6, "condition never became true: sink.recorded.count == 1")
        clock.advance(to: 2_000)
        fake.finish(.closed(code: 1000, reason: "done"))

        let settled7 = await waitUntil { sink.recorded.count == 2 }

        XCTAssertTrue(settled7, "condition never became true: sink.recorded.count == 2")
        XCTAssertEqual(
            sink.recorded[1],
            .closed(
                endpoint: socketEndpoint,
                code: 1000,
                sessionMillis: 1_000,
                messagesIn: 0,
                messagesOut: 0,
                bytesIn: 0,
                bytesOut: 0,
                clean: true
            )
        )
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(sink.recorded.count, 2, "a 1000 close is terminal, not a retry trigger")
    }

    func testSendWithoutALiveSessionThrowsInsteadOfSilentlyDropping() async {
        let connection = makeConnection(sink: nil, clock: TestClock(0)) { _ in
            throw AppError.timeout(URLError(.timedOut))
        }
        do {
            try await connection.send(.text("x"))
            XCTFail("expected notConnected")
        } catch let error as WebSocketConnectionError {
            XCTAssertEqual(error, .notConnected)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testBackoffGrowsExponentiallyAndIsCappedAndJittered() {
        let policy = WebSocketRetryPolicy(
            maxAttempts: 10,
            initialDelaySeconds: 1,
            maxDelaySeconds: 8,
            multiplier: 2,
            jitterRatio: 0.2,
            resetAfterConnectedSeconds: 30
        )
        // randomValue 0.5 is the middle of [0, 1), i.e. a jitter factor of exactly 1.
        XCTAssertEqual(policy.delaySeconds(attempt: 1, randomValue: 0.5), 1, accuracy: 0.0001)
        XCTAssertEqual(policy.delaySeconds(attempt: 2, randomValue: 0.5), 2, accuracy: 0.0001)
        XCTAssertEqual(policy.delaySeconds(attempt: 3, randomValue: 0.5), 4, accuracy: 0.0001)
        XCTAssertEqual(policy.delaySeconds(attempt: 4, randomValue: 0.5), 8, accuracy: 0.0001)
        // Capped: attempt 5 would be 16 s without the ceiling.
        XCTAssertEqual(policy.delaySeconds(attempt: 5, randomValue: 0.5), 8, accuracy: 0.0001)
        // Jitter: ±20 % around the capped value, never outside it.
        XCTAssertEqual(policy.delaySeconds(attempt: 5, randomValue: 0), 6.4, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(policy.delaySeconds(attempt: 5, randomValue: 0.999), 9.6)
        // Jitter off ⇒ no jitter, whatever the draw.
        let unjittered = WebSocketRetryPolicy(
            maxAttempts: 3,
            initialDelaySeconds: 2,
            maxDelaySeconds: 60,
            multiplier: 2,
            jitterRatio: 0,
            resetAfterConnectedSeconds: 30
        )
        XCTAssertEqual(unjittered.delaySeconds(attempt: 2, randomValue: 0), 4, accuracy: 0.0001)
    }

    func testEndpointLabelNeverCarriesTheQueryString() {
        // The query is where an auth token legitimately lives on some backends; forwarding it would
        // put a credential into an analytics backend.
        XCTAssertEqual(
            WebSocketMetrics.endpointLabel(
                for: URL(string: "wss://api.example.com/v1/stream?access_token=secret#frag")!
            ),
            "api.example.com/v1/stream"
        )
        XCTAssertEqual(
            WebSocketMetrics.endpointLabel(for: URL(string: "wss://api.example.com")!),
            "api.example.com"
        )
    }

    func testMessageByteCountUsesUTF8ForTextAndCountForBinary() {
        XCTAssertEqual(WebSocketMessage.text("hi").metricByteCount, 2)
        XCTAssertEqual(WebSocketMessage.text("中文").metricByteCount, 6)
        XCTAssertEqual(WebSocketMessage.binary(Data([0, 1, 2, 3])).metricByteCount, 4)
    }

    func testEventNamesMatchTheAndroidBridge() {
        XCTAssertEqual(WebSocketMetricEvent.opened(endpoint: "e", handshakeMillis: 1, attempt: 0).name, "ws_opened")
        XCTAssertEqual(
            WebSocketMetricEvent.reconnecting(endpoint: "e", attempt: 1, delayMillis: 2, reason: "r").name,
            "ws_reconnecting"
        )
        XCTAssertEqual(
            WebSocketMetricEvent.closed(
                endpoint: "e",
                code: 1000,
                sessionMillis: 3,
                messagesIn: 4,
                messagesOut: 5,
                bytesIn: 6,
                bytesOut: 7,
                clean: true
            ).name,
            "ws_closed"
        )
        XCTAssertEqual(
            WebSocketMetricEvent.failed(endpoint: "e", reason: "r", sessionMillis: 8, attempt: 1).name,
            "ws_failed"
        )
    }

    func testNilSinkKeepsTheConnectionWorkingWithoutReporting() async {
        let fake = FakeWebSocketConnection()
        let connection = makeConnection(sink: nil, clock: TestClock(1_000)) { _ in fake }
        connection.connect()
        let settled8 = await waitUntil { connection.state == .open }
        XCTAssertTrue(settled8, "condition never became true: connection.state == .open")
        connection.close(code: 1000, reason: nil)
        XCTAssertEqual(connection.state, .closed(code: 1000, reason: nil))
    }
}

/// First-caller-wins latch, so a factory closure can answer differently on the second attempt
/// without the test needing `var` in a `@Sendable`-hostile place.
private final class Once {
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
