import Foundation

/// Backoff for the managed socket — a pure value type, so the arithmetic is testable without a
/// socket, a clock or a `Task`.
///
/// Mirrors Android's `WebSocketRetryPolicy` (`core-net/.../ws/WebSocketConfig.kt`) on the points
/// that matter:
///
/// - exponential growth with a ceiling;
/// - **jitter**, so N clients dropped by one server restart do not reconnect in lockstep;
/// - the attempt counter only resets after a connection has *stayed up* for
///   `resetAfterConnectedSeconds`. Resetting on "it connected once" turns a server that accepts
///   and immediately drops into a hot loop at the initial delay — the exact failure Android's
///   policy documents.
public struct WebSocketRetryPolicy: Equatable, Sendable {
    /// How many retries are tolerated. `0` means "one attempt, no retry" (cf. `RetryPolicy.disabled`).
    public var maxAttempts: Int
    public var initialDelaySeconds: Double
    public var maxDelaySeconds: Double
    public var multiplier: Double
    /// `0.2` = the real delay lands in `[0.8, 1.2] ×` the computed one.
    public var jitterRatio: Double
    /// A session that lived at least this long resets the attempt counter when it ends.
    public var resetAfterConnectedSeconds: Double

    public init(
        maxAttempts: Int = .max,
        initialDelaySeconds: Double = 1,
        maxDelaySeconds: Double = 60,
        multiplier: Double = 2,
        jitterRatio: Double = 0.2,
        resetAfterConnectedSeconds: Double = 30
    ) {
        self.maxAttempts = maxAttempts
        self.initialDelaySeconds = initialDelaySeconds
        self.maxDelaySeconds = maxDelaySeconds
        self.multiplier = multiplier
        self.jitterRatio = jitterRatio
        self.resetAfterConnectedSeconds = resetAfterConnectedSeconds
    }

    /// No retry at all — one attempt, then give up.
    public static let disabled = WebSocketRetryPolicy(maxAttempts: 0)

    /// The pause before retry number `attempt` (1-based: the number of failures so far).
    ///
    /// - Parameter randomValue: injected in `0..<1` (as `SamplingTelemetry` injects its draw), so
    ///   a test gets a deterministic jitter. Mapped to `[-1, 1)` exactly like Android's
    ///   `random.nextDouble(-jitterRatio, jitterRatio)`.
    public func delaySeconds(attempt: Int, randomValue: Double) -> Double {
        let exponent = Double(max(0, attempt - 1))
        let raw = initialDelaySeconds * pow(multiplier, exponent)
        let capped = min(raw, maxDelaySeconds)
        let jitterFactor: Double
        if jitterRatio <= 0 {
            jitterFactor = 1
        } else {
            let unit = min(max(randomValue, 0), 1)
            jitterFactor = 1 + (unit * 2 - 1) * jitterRatio
        }
        return max(0, capped * jitterFactor)
    }
}

/// A `WebSocketConnection` that owns the retry loop for you, and the only place a socket's
/// lifecycle reaches a `WebSocketMetricsSink`.
///
/// Android gets this from `RealWebSocketConnection` (a serialized state machine over a control
/// channel). Swift has no equivalent need for that machinery here: `URLSessionWebSocketTask`
/// already delivers messages as an `AsyncStream`, so the loop is "open, forward messages until
/// the stream ends, decide, back off, repeat".
///
/// **The reporting invariant, and the reason this type exists rather than four loose callbacks:**
/// one attempt produces **exactly one** terminal event — `closed` when it opened and ended with
/// an RFC 6455 close code, `failed` otherwise (never opened, or died with a transport error).
/// A `reconnecting` may follow, but a *second* terminal event for the same attempt never does.
/// That is what stops "one failure" from being counted twice in a dashboard, and
/// `close()` participates in the same guard: it reports the terminal event synchronously and the
/// retry loop then stays silent for that session.
/// `@unchecked Sendable`: the retry loop runs on a `Task` while `close()`/`send()` arrive from the
/// host's thread, so the class is genuinely shared. `stateStorage`, `session`, `active`, `loop` and
/// `userClosed` are only ever read or written with `lock` held; `streamContinuation` and `stream`
/// are `AsyncStream` primitives (thread-safe by contract) and the remaining stored properties
/// (`config`, `retryPolicy`, `metricsSink`, the four injected closures) are `let`.
public final class ManagedWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    /// Builds one raw attempt. Injected so tests drive the loop without a socket, and so the
    /// composition root can hand in `WebSocketFactory.makeConnection` (which is instrumented
    /// *only* when used directly; a managed connection builds sink-free attempts itself).
    public typealias ConnectionFactory = (WebSocketConfig) async throws -> WebSocketConnection

    private enum CloseCode {
        /// RFC 6455 "normal closure".
        static let normal = 1000
        /// RFC 6455 reserved "abnormal closure, no close frame". Used for the terminal state of a
        /// session the policy gave up on; the public `WebSocketState` enum has no `.failed` case and
        /// adding one would be a source-breaking change for every host that switches over it.
        static let abnormal = 1006
        /// `URLSession` reports transport errors as negative `NSURLError`/POSIX codes, which can
        /// never collide with the 1000–4999 range RFC 6455 reserves for close frames.
        static let rfcRange = 1000...4999
    }

    private struct Session {
        var counters = WebSocketSessionCounters()
        var startedAtMillis: Int64 = 0
        var isActive = false
    }

    private let config: WebSocketConfig
    private let retryPolicy: WebSocketRetryPolicy
    private let metricsSink: WebSocketMetricsSink?
    private let makeConnection: ConnectionFactory
    private let nowMillis: () -> Int64
    private let sleepMillis: (Int64) async -> Void
    private let randomValue: () -> Double

    private let lock = NSLock()
    private var stateStorage: WebSocketState = .connecting
    private var session = Session()
    private var active: WebSocketConnection?
    private var loop: Task<Void, Never>?
    private var userClosed = false

    private let stream: AsyncStream<WebSocketMessage>
    private let streamContinuation: AsyncStream<WebSocketMessage>.Continuation

    /// - Parameters:
    ///   - metricsSink: `nil` (the default) keeps this connection exactly as it would be without
    ///     the sink — the sink is a defaulted parameter, never a required dependency.
    ///   - nowMillis: injectable clock; production is wall-clock millis.
    ///   - sleepMillis: injectable backoff sleep, so a test observes the delay without waiting.
    ///   - randomValue: injectable jitter draw in `0..<1`.
    ///   - makeConnection: builds one attempt.
    public init(
        config: WebSocketConfig,
        retryPolicy: WebSocketRetryPolicy = WebSocketRetryPolicy(),
        metricsSink: WebSocketMetricsSink? = nil,
        nowMillis: @escaping () -> Int64 = ManagedWebSocketConnection.wallClockMillis,
        sleepMillis: @escaping (Int64) async -> Void = ManagedWebSocketConnection.realSleep,
        randomValue: @escaping () -> Double = { Double.random(in: 0..<1) },
        makeConnection: @escaping ConnectionFactory
    ) {
        self.config = config
        self.retryPolicy = retryPolicy
        self.metricsSink = metricsSink
        self.nowMillis = nowMillis
        self.sleepMillis = sleepMillis
        self.randomValue = randomValue
        self.makeConnection = makeConnection

        var captured: AsyncStream<WebSocketMessage>.Continuation?
        self.stream = AsyncStream { captured = $0 }
        self.streamContinuation = captured!
    }

    // Both statics are `@Sendable` because they are handed out to any isolation domain: the
    // production `nowMillis`/`sleepMillis` defaults below used to read as plain function values,
    // which Swift 6 rejects as a concurrency-unsafe global. Neither closure captures anything
    // mutable, so the annotation is a statement of fact rather than a suppression.
    public static let wallClockMillis: @Sendable () -> Int64 = {
        WebSocketClock.millis()
    }

    public static let realSleep: @Sendable (Int64) async -> Void = { millis in
        guard millis > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(millis) * 1_000_000)
    }

    // MARK: - WebSocketConnection

    public var state: WebSocketState {
        lock.lock()
        defer { lock.unlock() }
        return stateStorage
    }

    /// One stream for the whole managed lifetime (not one per attempt): a consumer subscribed
    /// across a reconnect keeps receiving, which is the point of a managed connection.
    public var messages: AsyncStream<WebSocketMessage> { stream }

    /// `host + path`, the label every metric event carries.
    public var endpoint: String { WebSocketMetrics.endpointLabel(for: config.url) }

    /// Starts the retry loop. Idempotent: a second call while it runs does nothing, and a call after
    /// the connection reached a terminal state (either an explicit `close()` or a loop that ended on
    /// its own — peer close, retry budget exhausted) does nothing: a terminal state is terminal, and
    /// the way to reconnect is a new connection from the factory.
    ///
    /// That last part is not pedantry. `finish()` closes the message stream, so restarting the loop
    /// on the same object used to produce `.open` with a finished `AsyncStream`: every inbound
    /// message silently vanished while telemetry happily reported a new `ws_opened`.
    ///
    /// The loop retains the connection while it runs, so a host that no longer wants the socket must
    /// call `close()` rather than only dropping its reference — the same contract as Android's
    /// scope-owned `WebSocketConnection`.
    public func connect() {
        lock.lock()
        let alreadyRunning = loop != nil
        let closed = userClosed
        if !alreadyRunning && !closed {
            loop = Task { await self.runLoop() }
        }
        lock.unlock()
    }

    public func send(_ message: WebSocketMessage) async throws {
        guard let connection = currentActive() else { throw WebSocketConnectionError.notConnected }
        try await connection.send(message)
        countOutbound(message)
    }

    /// Normal shutdown. Reports the session's `closed` event and stops retrying; a `close()`
    /// before any session existed reports nothing (there is no session to describe).
    public func close(code: Int, reason: String?) {
        lock.lock()
        userClosed = true
        let connection = active
        active = nil
        let event = takeTerminalCloseEvent(code: code, reason: reason)
        stateStorage = .closed(code: code, reason: reason)
        let driver = loop
        loop = nil
        lock.unlock()

        emit(event)
        // Inner close first, so the retry loop's `for await` sees the stream end and returns
        // without a second terminal event (the guard in `takeTerminalCloseEvent` already claimed
        // it, this just makes the loop agree).
        connection?.close(code: code, reason: reason)
        streamContinuation.finish()
        driver?.cancel()
    }

    // MARK: - Retry loop

    private func runLoop() async {
        var failures = 0
        while !Task.isCancelled {
            if isUserClosed { return }
            setState(.connecting)
            let attemptStartedAt = nowMillis()
            let connection: WebSocketConnection
            do {
                connection = try await makeConnection(config)
            } catch {
                if isUserClosed || Task.isCancelled { return }
                failures += 1
                let reason = Self.describe(error)
                // Never opened ⇒ `failed` with a zero session. Same rule as Android's
                // `AttemptOutcome.Failed` branch, which reports `sessionMillis = 0`.
                emit(.failed(endpoint: endpoint, reason: reason, sessionMillis: 0, attempt: failures))
                guard await waitBeforeRetry(failures: failures, reason: reason) else { return }
                continue
            }

            if isUserClosed || Task.isCancelled {
                connection.close(code: CloseCode.normal, reason: nil)
                return
            }

            attach(connection, startedAtMillis: attemptStartedAt)
            emit(
                .opened(
                    endpoint: endpoint,
                    handshakeMillis: max(0, nowMillis() - attemptStartedAt),
                    attempt: failures
                )
            )
            setState(.open)

            await forward(from: connection)

            if isUserClosed { return }
            let endedState = connection.state
            guard let ended = detachSession() else { return }
            let sessionMillis = max(0, nowMillis() - ended.startedAtMillis)

            switch endedState {
            case let .closed(code, reason):
                if CloseCode.rfcRange.contains(code) {
                    let clean = code == CloseCode.normal
                    emit(
                        .closed(
                            endpoint: endpoint,
                            code: code,
                            sessionMillis: sessionMillis,
                            messagesIn: ended.counters.messagesIn,
                            messagesOut: ended.counters.messagesOut,
                            bytesIn: ended.counters.bytesIn,
                            bytesOut: ended.counters.bytesOut,
                            clean: clean
                        )
                    )
                    if clean {
                        // The peer said goodbye properly: terminal, do not reconnect.
                        finish(state: .closed(code: code, reason: reason))
                        return
                    }
                } else {
                    // A non-RFC code is a transport failure wearing a close-code costume.
                    emit(
                        .failed(
                            endpoint: endpoint,
                            reason: reason ?? "transport failure",
                            sessionMillis: sessionMillis,
                            attempt: failures + 1
                        )
                    )
                }
            case .connecting, .open, .closing:
                // The stream ended without a terminal state (a substituted connection, or an
                // upstream that just finished). Treated as a failure rather than a clean close:
                // claiming "clean" here would hide a real drop.
                emit(
                    .failed(
                        endpoint: endpoint,
                        reason: "socket stream ended without a close frame",
                        sessionMillis: sessionMillis,
                        attempt: failures + 1
                    )
                )
            }

            if Double(sessionMillis) >= retryPolicy.resetAfterConnectedSeconds * 1000 {
                failures = 0
            }
            failures += 1
            guard await waitBeforeRetry(failures: failures, reason: "socket ended abnormally") else {
                return
            }
        }
    }

    /// Forwards one attempt's messages into the managed stream, counting as it goes.
    /// Returns when the attempt's stream finishes (close, peer close, or receive failure).
    private func forward(from connection: WebSocketConnection) async {
        for await message in connection.messages {
            countInbound(message)
            streamContinuation.yield(message)
        }
    }

    /// - Returns: `true` when the caller should attempt again.
    private func waitBeforeRetry(failures: Int, reason: String) async -> Bool {
        guard failures <= retryPolicy.maxAttempts else {
            finish(state: .closed(code: CloseCode.abnormal, reason: reason))
            return false
        }
        if isUserClosed || Task.isCancelled { return false }
        let delayMillis = Int64(
            (retryPolicy.delaySeconds(attempt: failures, randomValue: randomValue()) * 1000).rounded()
        )
        // Between attempts there is no live connection, so `state` must stop claiming `.open`.
        // Leaving it at the dead session's `.open` made the public state contradict `send`
        // (`.notConnected`) for the whole backoff, which is exactly what a screen renders as
        // "connected, but every message fails". `WebSocketState` deliberately has no `.reconnecting`
        // case (adding one breaks every exhaustive switch in the hosts), so `.connecting` — "the
        // next attempt is being prepared" — is the honest neighbour.
        setState(.connecting)
        emit(
            .reconnecting(
                endpoint: endpoint,
                attempt: failures,
                delayMillis: delayMillis,
                reason: reason
            )
        )
        await sleepMillis(delayMillis)
        return !isUserClosed && !Task.isCancelled
    }

    // MARK: - Bookkeeping

    private var isUserClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return userClosed
    }

    /// Locking lives in a synchronous helper: `NSLock.lock()` is unavailable from an asynchronous
    /// context (`send` is the only async caller), and hoisting it out keeps the module warning-free
    /// without pretending the lock is an async-safe primitive.
    private func currentActive() -> WebSocketConnection? {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    private func setState(_ state: WebSocketState) {
        lock.lock()
        stateStorage = state
        lock.unlock()
    }

    private func attach(_ connection: WebSocketConnection, startedAtMillis: Int64) {
        lock.lock()
        active = connection
        session = Session(counters: WebSocketSessionCounters(), startedAtMillis: startedAtMillis, isActive: true)
        lock.unlock()
    }

    /// Claims the session for a terminal report. Returns `nil` when there is nothing left to
    /// report (already claimed by `close()`, or no session ever opened) — this is the dedup gate.
    private func detachSession() -> Session? {
        lock.lock()
        defer { lock.unlock() }
        guard session.isActive else { return nil }
        let ended = session
        session.isActive = false
        active = nil
        return ended
    }

    private func takeTerminalCloseEvent(code: Int, reason: String?) -> WebSocketMetricEvent? {
        guard session.isActive else { return nil }
        let ended = session
        session.isActive = false
        return .closed(
            endpoint: endpoint,
            code: code,
            sessionMillis: max(0, nowMillis() - ended.startedAtMillis),
            messagesIn: ended.counters.messagesIn,
            messagesOut: ended.counters.messagesOut,
            bytesIn: ended.counters.bytesIn,
            bytesOut: ended.counters.bytesOut,
            clean: code == CloseCode.normal
        )
    }

    private func countInbound(_ message: WebSocketMessage) {
        lock.lock()
        session.counters.recordInbound(message)
        lock.unlock()
    }

    private func countOutbound(_ message: WebSocketMessage) {
        lock.lock()
        session.counters.recordOutbound(message)
        lock.unlock()
    }

    private func finish(state: WebSocketState) {
        lock.lock()
        stateStorage = state
        active = nil
        session.isActive = false
        loop = nil
        // A terminal state is terminal: `finish` closes the message stream, so a later `connect()`
        // would restart the loop on a *finished* `AsyncStream` — state `.open`, every inbound
        // message silently dropped, and a fresh `ws_opened` in telemetry for a connection the host
        // cannot receive on. Latching `userClosed` here makes `connect()` a no-op after the loop
        // ends by itself (peer close, retry budget exhausted) exactly as it already was after an
        // explicit `close()`. Reconnecting is a new connection from the factory.
        userClosed = true
        lock.unlock()
        streamContinuation.finish()
    }

    private func emit(_ event: WebSocketMetricEvent?) {
        guard let event else { return }
        metricsSink?.onWebSocketEvent(event)
    }

    private static func describe(_ error: any Error) -> String {
        if let appError = error as? AppError { return appError.errorDescription ?? "\(appError.kind)" }
        return error.localizedDescription
    }
}
