import Foundation
import XCTest

@testable import AppKitNet

// MARK: - Test doubles

/// One scripted connection attempt.
///
/// Different from the double in `WebSocketMetricsTests` on one point that matters here: it can end
/// its **message stream** without changing its state, which is the "upstream just finished" case (a
/// substituted connection, or a transport that closes the stream instead of reporting a close code).
/// The managed connection has to classify that too, and mis-classifying it as a clean close would
/// hide a real drop.
private final class ScriptedSocket: WebSocketConnection {
    private let lock = NSLock()
    private var stateStorage: WebSocketState
    private var continuation: AsyncStream<WebSocketMessage>.Continuation?
    private let stream: AsyncStream<WebSocketMessage>
    private var sentStorage: [WebSocketMessage] = []
    private var closeStorage: [Int] = []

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

    var sentMessages: [WebSocketMessage] {
        lock.lock()
        defer { lock.unlock() }
        return sentStorage
    }

    var closeCodes: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return closeStorage
    }

    func send(_ message: WebSocketMessage) async throws {
        recordSend(message)
    }

    private func recordSend(_ message: WebSocketMessage) {
        lock.lock()
        sentStorage.append(message)
        lock.unlock()
    }

    func close(code: Int, reason: String?) {
        lock.lock()
        closeStorage.append(code)
        let continuation = self.continuation
        self.continuation = nil
        stateStorage = .closed(code: code, reason: reason)
        lock.unlock()
        continuation?.finish()
    }

    func deliver(_ message: WebSocketMessage) {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(message)
    }

    /// Sets the terminal state, then ends the stream — the ordinary "the socket died" path.
    func end(in state: WebSocketState) {
        lock.lock()
        stateStorage = state
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
    }

    /// Ends the stream while leaving `state` untouched.
    func endStreamOnly() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
    }
}

private final class TestClock {
    private let lock = NSLock()
    private var millis: Int64

    init(_ millis: Int64) { self.millis = millis }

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

/// `@unchecked Sendable` because it is captured by `Task { for await … }` closures. Every field
/// is only touched inside `lock`, so this is a statement about the lock.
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

/// Answers each attempt from a list; the last entry repeats.
private final class AttemptScript {
    private let lock = NSLock()
    private var entries: [Result<WebSocketConnection, any Error>]
    private var storage = 0

    init(_ entries: [Result<WebSocketConnection, any Error>]) {
        self.entries = entries
    }

    func next() throws -> WebSocketConnection {
        lock.lock()
        let entry = entries[min(storage, entries.count - 1)]
        storage += 1
        lock.unlock()
        return try entry.get()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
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

private let streamURL = URL(string: "wss://socket.example.com/v1/stream?access_token=secret")!
private let streamEndpoint = "socket.example.com/v1/stream"
// A computed property, not a `let`: `WebSocketConnection` is deliberately *not* `Sendable` (it is
// a host-implementable protocol, and widening it is a breaking change for implementers that this
// migration has no business making), so a global `let` of `Result<…>` over it is rejected. Each
// access builds a fresh value, which the call sites want anyway.
private var timeoutFailure: Result<WebSocketConnection, any Error> {
    .failure(AppError.timeout(URLError(.timedOut)))
}
private let droppedByTransport = WebSocketState.closed(code: -1005, reason: "connection lost")

/// One attempt, then give up: keeps every "exactly one terminal event" assertion stable, because a
/// loop that is allowed to retry keeps producing events the test would have to race.
private let singleShotPolicy = WebSocketRetryPolicy(
    maxAttempts: 0,
    initialDelaySeconds: 1,
    maxDelaySeconds: 1,
    multiplier: 1,
    jitterRatio: 0,
    resetAfterConnectedSeconds: 30
)

private let retryingPolicy = WebSocketRetryPolicy(
    maxAttempts: 3,
    initialDelaySeconds: 1,
    maxDelaySeconds: 4,
    multiplier: 2,
    jitterRatio: 0,
    resetAfterConnectedSeconds: 30
)

/// The lifecycle rules a dashboard and a reconnecting screen both depend on: exactly one terminal
/// event per attempt, `close()` really is terminal, and the counters describe one session.
final class WebSocketLifecycleTests: XCTestCase {
    // MARK: - One terminal event per attempt

    func testAStreamThatEndsWithoutATerminalStateIsReportedAsFailedNotClosed() async {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket(state: .open)
        let connection = makeConnection(
            sink: sink,
            policy: singleShotPolicy,
            script: AttemptScript([.success(socket)])
        )

        connection.connect()
        let settled1 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled1, "condition never became true: waitUntil { sink.recorded.count == 1 }")

        // The stream ends, but nothing said *how* it ended. Claiming a clean close here would hide
        // a dropped socket; the honest report is a failure.
        socket.endStreamOnly()

        let settled2 = await waitUntil { connection.state == .closed(code: 1006, reason: "socket ended abnormally") }
        XCTAssertTrue(settled2, "condition never became true: connection gave up")
        // The *state* carries the loop's own reason ("socket ended abnormally"), the event carries
        // the specific one — the terminal state is the give-up, not a second report of the drop.
        // Exactly: opened, then one terminal failure. No `ws_closed`, and no second event for
        // "gave up" (a dashboard would count it twice).
        XCTAssertEqual(
            sink.recorded,
            [
                .opened(endpoint: streamEndpoint, handshakeMillis: 0, attempt: 0),
                .failed(
                    endpoint: streamEndpoint,
                    reason: "socket stream ended without a close frame",
                    sessionMillis: 0,
                    attempt: 1
                ),
            ]
        )
    }

    func testAnAttemptThatNeverOpenedReportsOneFailureWithAZeroSession() async {
        let sink = RecordingWebSocketMetricsSink()
        let connection = makeConnection(
            sink: sink,
            policy: WebSocketRetryPolicy(
                maxAttempts: 1,
                initialDelaySeconds: 1,
                maxDelaySeconds: 1,
                multiplier: 1,
                jitterRatio: 0,
                resetAfterConnectedSeconds: 30
            ),
            script: AttemptScript([
                .failure(AppError.noConnectivity(URLError(.notConnectedToInternet))),
            ])
        )

        connection.connect()
        let settled3 = await waitUntil { connection.state == .closed(code: 1006, reason: "No network connectivity.") }
        XCTAssertTrue(settled3, "condition never became true: waitUntil { connection.state == .closed(code: 1006, reason: 'No network connectivity.') }")

        // `sessionMillis: 0` on a session that never opened, and the attempt number counts the
        // failures, not the attempts.
        XCTAssertEqual(
            sink.recorded,
            [
                .failed(endpoint: streamEndpoint, reason: "No network connectivity.", sessionMillis: 0, attempt: 1),
                .reconnecting(endpoint: streamEndpoint, attempt: 1, delayMillis: 1_000, reason: "No network connectivity."),
                .failed(endpoint: streamEndpoint, reason: "No network connectivity.", sessionMillis: 0, attempt: 2),
            ]
        )
    }

    func testATransportCloseCodeIsAFailureNotAClose() async {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket()
        let connection = makeConnection(
            sink: sink,
            policy: singleShotPolicy,
            script: AttemptScript([.success(socket)])
        )

        connection.connect()
        let settled4 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled4, "condition never became true: waitUntil { sink.recorded.count == 1 }")

        // -1005 (NSURLErrorNetworkConnectionLost) sits outside RFC 6455's 1000–4999 range, so it is
        // a transport failure wearing a close-code costume.
        socket.end(in: droppedByTransport)

        let settled5 = await waitUntil { sink.recorded.count == 2 }
        XCTAssertTrue(settled5, "condition never became true: waitUntil { sink.recorded.count == 2 }")
        XCTAssertEqual(
            sink.recorded[1],
            .failed(endpoint: streamEndpoint, reason: "connection lost", sessionMillis: 0, attempt: 1)
        )
        XCTAssertEqual(sink.recorded.filter { $0.name == "ws_closed" }.count, 0)
    }

    func testAPeerCloseWithAnAbnormalRFC6455CodeIsReportedAsUnclean() async {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket()
        let connection = makeConnection(
            sink: sink,
            policy: singleShotPolicy,
            script: AttemptScript([.success(socket)])
        )

        connection.connect()
        let settled6 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled6, "condition never became true: waitUntil { sink.recorded.count == 1 }")
        socket.end(in: .closed(code: 1011, reason: "server error"))

        let settled7 = await waitUntil { sink.recorded.count == 2 }
        XCTAssertTrue(settled7, "condition never became true: waitUntil { sink.recorded.count == 2 }")
        // 1011 is a real close frame, so it is `closed` — but not `clean`, and the peer's code is
        // carried through instead of being replaced by a generic failure.
        XCTAssertEqual(
            sink.recorded[1],
            .closed(
                endpoint: streamEndpoint,
                code: 1011,
                sessionMillis: 0,
                messagesIn: 0,
                messagesOut: 0,
                bytesIn: 0,
                bytesOut: 0,
                clean: false
            )
        )
    }

    // MARK: - close() is terminal

    func testCloseBeforeAnySessionReportsNothing() {
        let sink = RecordingWebSocketMetricsSink()
        let connection = makeConnection(sink: sink, script: AttemptScript([.success(ScriptedSocket())]))

        // There is no session to describe, so inventing a `ws_closed` with zero counters would be
        // reporting a connection that never existed.
        connection.close(code: 1000, reason: nil)

        XCTAssertEqual(sink.recorded.count, 0)
        XCTAssertEqual(connection.state, .closed(code: 1000, reason: nil))
    }

    func testCloseWinsOverASocketThatDiesRightAfterwards() async {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket()
        let script = AttemptScript([.success(socket)])
        let connection = makeConnection(sink: sink, script: script)

        connection.connect()
        let settled8 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled8, "condition never became true: waitUntil { sink.recorded.count == 1 }")
        connection.close(code: 1000, reason: "bye")
        XCTAssertEqual(sink.recorded.count, 2)

        // The retry loop is still winding down and sees the same session end; it must stay silent.
        socket.end(in: droppedByTransport)

        let settled9 = await waitUntil { connection.state == .closed(code: 1000, reason: "bye") }
        XCTAssertTrue(settled9, "condition never became true: waitUntil { connection.state == .closed(code: 1000, reason: 'bye') }")
        XCTAssertEqual(sink.recorded.count, 2, "exactly one terminal event: \(sink.recorded)")
        XCTAssertEqual(script.count, 1, "close() must never lead to another attempt")
    }

    func testCloseWhileConnectingStopsThePendingAttemptFromEverOpening() async {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket()
        let entered = Signal()
        let gate = Signal()
        let script = AttemptScript([.success(socket)])
        let connection = makeConnection(
            sink: sink,
            script: script,
            beforeAttempt: {
                entered.fire()
                await gate.wait()
            }
        )

        connection.connect()
        // Deterministic: close only once the loop is genuinely inside the attempt factory, which is
        // the window a user tapping "back" mid-handshake lands in.
        await entered.wait()
        connection.close(code: 1000, reason: "cancelled while connecting")
        gate.fire()

        let settled10 = await waitUntil { socket.closeCodes == [1000] }
        XCTAssertTrue(settled10, "condition never became true: the pending attempt was never cancelled")
        // No `opened` (it never opened) and no terminal event (no session): a close during the
        // handshake must not manufacture metrics for a connection that never existed.
        XCTAssertEqual(sink.recorded.count, 0, "events: \(sink.recorded)")
        XCTAssertEqual(script.count, 1)
    }

    func testConnectIsIdempotentAndDoesNothingAfterClose() async {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket()
        let script = AttemptScript([.success(socket)])
        let connection = makeConnection(sink: sink, script: script)

        connection.connect()
        connection.connect()
        let settled11 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled11, "condition never became true: waitUntil { sink.recorded.count == 1 }")
        XCTAssertEqual(script.count, 1, "a second connect() must not start a second loop")

        connection.close(code: 1000, reason: nil)
        connection.connect()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(script.count, 1, "a closed connection is terminal; connect() is a no-op")
        XCTAssertEqual(sink.recorded.count, 2)
    }

    // MARK: - Retry budget + reset rule

    func testGivingUpIsATerminalStateNotAnExtraEvent() async {
        let sink = RecordingWebSocketMetricsSink()
        let script = AttemptScript([timeoutFailure])
        let connection = makeConnection(sink: sink, policy: singleShotPolicy, script: script)

        connection.connect()
        let settled12 = await waitUntil { connection.state == .closed(code: 1006, reason: "The request timed out.") }
        XCTAssertTrue(settled12, "condition never became true: waitUntil { connection.state == .closed(code: 1006, reason: 'The request timed out.') }")

        // `maxAttempts: 0` = one attempt total, and giving up is expressed through `state` (the RFC
        // 6455 "abnormal closure" code), never as a second event.
        XCTAssertEqual(script.count, 1)
        XCTAssertEqual(
            sink.recorded,
            [.failed(endpoint: streamEndpoint, reason: "The request timed out.", sessionMillis: 0, attempt: 1)]
        )
    }

    func testTheAttemptCounterOnlyResetsAfterASessionStayedUpLongEnough() async {
        let sink = RecordingWebSocketMetricsSink()
        let clock = TestClock(1_000)
        let shortLived = ScriptedSocket()
        let longLived = ScriptedSocket()
        let connection = makeConnection(
            sink: sink,
            policy: WebSocketRetryPolicy(
                maxAttempts: 2,
                initialDelaySeconds: 1,
                maxDelaySeconds: 4,
                multiplier: 2,
                jitterRatio: 0,
                resetAfterConnectedSeconds: 30
            ),
            script: AttemptScript([
                .success(shortLived),
                .success(longLived),
                timeoutFailure,
            ]),
            clock: clock
        )

        connection.connect()
        let settled13 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled13, "condition never became true: waitUntil { sink.recorded.count == 1 }")

        // Session 1 died after 1 s — far below the 30 s reset threshold, so the counter keeps going.
        clock.advance(to: 2_000)
        shortLived.end(in: droppedByTransport)
        let settled14 = await waitUntil { sink.recorded.count == 4 }
        XCTAssertTrue(settled14, "condition never became true: waitUntil { sink.recorded.count == 4 }")

        // Session 2 lived 31 s — long enough to reset, so the next attempt is numbered 1 again.
        // Resetting on "it connected once" would turn an accept-then-drop server into a hot loop at
        // the initial delay, which is the failure this rule exists for.
        clock.advance(to: 33_000)
        longLived.end(in: droppedByTransport)

        let settled15 = await waitUntil { connection.state == .closed(code: 1006, reason: "The request timed out.") }
        XCTAssertTrue(settled15, "condition never became true: waitUntil { connection.state == .closed(code: 1006, reason: 'The request timed out.') }")

        XCTAssertEqual(failures(sink.recorded), [1, 2, 2, 3])
        XCTAssertEqual(reconnects(sink.recorded), [1, 1, 2])
    }

    func testTheBackoffHandedToTheSleeperIsWhatTheEventsAnnounce() async {
        let sink = RecordingWebSocketMetricsSink()
        let sleeps = DelayRecorder()
        let script = AttemptScript([timeoutFailure])
        let connection = ManagedWebSocketConnection(
            config: WebSocketConfig(url: streamURL),
            retryPolicy: WebSocketRetryPolicy(
                maxAttempts: 2,
                initialDelaySeconds: 1,
                maxDelaySeconds: 4,
                multiplier: 2,
                jitterRatio: 0,
                resetAfterConnectedSeconds: 30
            ),
            metricsSink: sink,
            nowMillis: { 0 },
            sleepMillis: { sleeps.append(Double($0) / 1000) },
            randomValue: { 0.5 },
            makeConnection: { _ in try script.next() }
        )

        connection.connect()
        let settled16 = await waitUntil { connection.state == .closed(code: 1006, reason: "The request timed out.") }
        XCTAssertTrue(settled16, "condition never became true: waitUntil { connection.state == .closed(code: 1006, reason: 'The request timed out.') }")

        // Exponential (1 s, 2 s), and the same numbers the `reconnecting` events announce — a metric
        // that disagrees with the real pause is worse than no metric.
        XCTAssertEqual(sleeps.delays, [1, 2])
        XCTAssertEqual(
            sink.recorded.compactMap { event -> Int64? in
                if case let .reconnecting(_, _, delayMillis, _) = event { return delayMillis }
                return nil
            },
            [1_000, 2_000]
        )
    }

    func testTheStateIsNotOpenWhileTheSocketIsBetweenAttempts() async {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket()
        let gate = Signal()
        let connection = ManagedWebSocketConnection(
            config: WebSocketConfig(url: streamURL),
            retryPolicy: retryingPolicy,
            metricsSink: sink,
            nowMillis: { 0 },
            // The backoff sleeps until the test releases it: the window a UI reads `state` in.
            sleepMillis: { _ in await gate.wait() },
            randomValue: { 0.5 },
            makeConnection: { _ in try AttemptScript([.success(socket)]).next() }
        )

        connection.connect()
        let settled17 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled17, "condition never became true: waitUntil { sink.recorded.count == 1 }")
        socket.end(in: droppedByTransport)
        let settled18 = await waitUntil { sink.recorded.count >= 3 }
        XCTAssertTrue(settled18, "condition never became true: waitUntil { sink.recorded.count >= 3 }")

        // There is no live attempt right now — `send` says so — and `state` must agree. Reporting
        // `.open` during the backoff is how a screen shows "connected" while every send fails.
        do {
            try await connection.send(.text("nobody is listening"))
            XCTFail("a send with no live attempt must fail")
        } catch let error as WebSocketConnectionError {
            XCTAssertEqual(error, .notConnected)
        } catch {
            XCTFail("expected notConnected, got \(error)")
        }
        XCTAssertEqual(connection.state, .connecting)

        gate.fire()
        connection.close(code: 1000, reason: nil)
    }

    // MARK: - Messaging

    func testCountersAccumulateOverOneSession() async throws {
        let sink = RecordingWebSocketMetricsSink()
        let socket = ScriptedSocket()
        let connection = makeConnection(sink: sink, script: AttemptScript([.success(socket)]))

        let box = MessageBox()
        let consumer = Task {
            for await message in connection.messages { box.append(message) }
        }

        connection.connect()
        let settled19 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled19, "condition never became true: waitUntil { sink.recorded.count == 1 }")

        try await connection.send(.text("hello"))
        try await connection.send(.binary(Data([1, 2, 3])))
        socket.deliver(.text("hi"))
        socket.deliver(.text("中文"))
        socket.deliver(.binary(Data([0, 1, 2, 3])))
        let settled20 = await waitUntil { box.messages.count == 3 }
        XCTAssertTrue(settled20, "condition never became true: waitUntil { box.messages.count == 3 }")

        connection.close(code: 1000, reason: nil)

        XCTAssertEqual(
            sink.recorded.last,
            .closed(
                endpoint: streamEndpoint,
                code: 1000,
                // 8 bytes out (5 + 3); 2 + 6 + 4 = 12 bytes in.
                sessionMillis: 0,
                messagesIn: 3,
                messagesOut: 2,
                bytesIn: 12,
                bytesOut: 8,
                clean: true
            )
        )
        // And the messages really reached the attempt, in order.
        XCTAssertEqual(socket.sentMessages, [.text("hello"), .binary(Data([1, 2, 3]))])
        consumer.cancel()
    }

    func testMessagesKeepFlowingAcrossAReconnect() async {
        let sink = RecordingWebSocketMetricsSink()
        let first = ScriptedSocket()
        let second = ScriptedSocket()
        let connection = makeConnection(
            sink: sink,
            script: AttemptScript([.success(first), .success(second)])
        )

        let box = MessageBox()
        let consumer = Task {
            for await message in connection.messages { box.append(message) }
        }

        connection.connect()
        let settled21 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled21, "condition never became true: waitUntil { sink.recorded.count == 1 }")
        first.deliver(.text("before"))
        first.end(in: droppedByTransport)

        let settled22 = await waitUntil { openedCount(sink.recorded) == 2 }
        XCTAssertTrue(settled22, "condition never became true: waitUntil { openedCount(sink.recorded) == 2 }")
        second.deliver(.text("after"))

        let settled23 = await waitUntil { box.messages.count == 2 }
        XCTAssertTrue(settled23, "condition never became true: waitUntil { box.messages.count == 2 }")
        // One stream for the whole managed lifetime: a consumer subscribed across a reconnect keeps
        // receiving instead of having to re-subscribe (and race the gap).
        XCTAssertEqual(box.messages, [.text("before"), .text("after")])
        consumer.cancel()
        connection.close(code: 1000, reason: nil)
    }

    func testSendWithoutALiveAttemptThrowsInsteadOfSilentlyDropping() async {
        let connection = makeConnection(
            sink: nil,
            policy: singleShotPolicy,
            script: AttemptScript([timeoutFailure])
        )

        do {
            try await connection.send(.text("x"))
            XCTFail("expected notConnected")
        } catch let error as WebSocketConnectionError {
            XCTAssertEqual(error, .notConnected)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testTheHandshakeMillisComeFromTheInjectedClock() async {
        let sink = RecordingWebSocketMetricsSink()
        let clock = TestClock(5_000)
        let connection = makeConnection(
            sink: sink,
            script: AttemptScript([.success(ScriptedSocket())]),
            clock: clock
        )

        connection.connect()
        let settled24 = await waitUntil { sink.recorded.count == 1 }
        XCTAssertTrue(settled24, "condition never became true: waitUntil { sink.recorded.count == 1 }")

        XCTAssertEqual(
            sink.recorded.first,
            .opened(endpoint: streamEndpoint, handshakeMillis: 0, attempt: 0)
        )
        connection.close(code: 1000, reason: nil)
    }

    // MARK: - Endpoint labelling

    func testTheEndpointNeverCarriesTheQueryString() {
        let connection = makeConnection(sink: nil, script: AttemptScript([.success(ScriptedSocket())]))

        // The query is where a token legitimately lives (`?access_token=`); shipping it to an
        // analytics backend ships a credential.
        XCTAssertEqual(connection.endpoint, streamEndpoint)
    }

    // MARK: - Helpers

    private func failures(_ events: [WebSocketMetricEvent]) -> [Int] {
        events.compactMap { event in
            if case let .failed(_, _, _, attempt) = event { return attempt }
            return nil
        }
    }

    private func reconnects(_ events: [WebSocketMetricEvent]) -> [Int] {
        events.compactMap { event in
            if case let .reconnecting(_, attempt, _, _) = event { return attempt }
            return nil
        }
    }

    private func openedCount(_ events: [WebSocketMetricEvent]) -> Int {
        events.filter { $0.name == "ws_opened" }.count
    }

    private func makeConnection(
        sink: WebSocketMetricsSink?,
        policy: WebSocketRetryPolicy = retryingPolicy,
        script: AttemptScript,
        clock: TestClock = TestClock(1_000),
        beforeAttempt: @escaping () async -> Void = {}
    ) -> ManagedWebSocketConnection {
        ManagedWebSocketConnection(
            config: WebSocketConfig(url: streamURL),
            retryPolicy: policy,
            metricsSink: sink,
            nowMillis: { clock.now },
            sleepMillis: { _ in },
            randomValue: { 0.5 },
            makeConnection: { _ in
                await beforeAttempt()
                return try script.next()
            }
        )
    }
}
