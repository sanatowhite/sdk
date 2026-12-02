import XCTest
@testable import AppKitDownloadKit

// MARK: - Deterministic doubles
//
// Every test below is driven by continuations and gates, never by `sleep`-and-hope. The two
// doubles here are what make that possible: a gate that suspends a transfer until the test lets it
// go, and a transport that behaves exactly as scripted (and honours cancellation).

/// A one-shot gate: `open()` releases every current and future `wait()`, and stays open.
///
/// Built on `AsyncStream` rather than a continuation table because the stream ends both when
/// `open()` finishes it *and* when the awaiting task is cancelled — the queue implements
/// `pause`/`cancel` by cancelling the worker task, so a gate that ignored cancellation would hang
/// the very transition under test.
final class TestGate: @unchecked Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        var captured: AsyncStream<Void>.Continuation!
        stream = AsyncStream<Void> { captured = $0 }
        continuation = captured
    }

    func open() {
        continuation.finish()
    }

    /// Suspends until `open()`. Throws `CancellationError` if the caller is cancelled first.
    func wait() async throws {
        for await _ in stream {}
        // The only two ways out of the loop are "opened" and "cancelled"; the second must not
        // look like a successful transfer.
        try Task.checkCancellation()
    }
}

/// A `DownloadTransport` that never touches the network: every attempt runs a scripted `Step`,
/// records what the queue asked for, and can park until the test opens a gate.
final class ControlledTransport: DownloadTransport, @unchecked Sendable {
    struct Call {
        let index: Int
        let url: URL
        let resumeFrom: Int64
        let destination: URL
        let allowsCellular: Bool
    }

    enum Step {
        /// Append `bytes`, report progress, finish.
        case succeed(bytes: Int)
        /// Append `before`, report progress, park on `gate`, then (if it ever opens) append `after`.
        case gated(before: Int, after: Int, gate: TestGate)
        /// Append `bytes`, report progress, throw.
        case fail(bytes: Int, error: DownloadError)
        /// Append `bytes`, report progress, then **return normally** while the declared total is
        /// still larger — what `URLSession` does when the connection closes early (peer died,
        /// proxy truncated the body, the user paused mid-flight).
        case truncated(bytes: Int)
    }

    private let lock = NSLock()
    private let steps: [Step]
    private let totalBytes: Int64
    private var recordedCalls: [Call] = []
    private var active = 0
    private var peak = 0
    private var reports = 0
    private var settledWaiters: [(threshold: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(steps: [Step] = [], totalBytes: Int64 = 100) {
        self.steps = steps
        self.totalBytes = totalBytes
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls
    }

    /// The high-water mark of concurrently *executing* transfers. The cap under test is exactly
    /// "this never exceeds `DownloadConfig.maxConcurrent`".
    var peakActive: Int {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }

    var progressReports: Int {
        lock.lock()
        defer { lock.unlock() }
        return reports
    }

    /// Resolves once `count` attempts have committed their bytes and reached their decision point
    /// (parked on a gate, about to finish, or about to throw) — a continuation, not a timer.
    func waitForAttempts(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if recordedCalls.count >= count {
                lock.unlock()
                continuation.resume()
                return
            }
            settledWaiters.append((count, continuation))
            lock.unlock()
        }
    }

    func transfer(
        _ request: DownloadTransferRequest,
        onProgress: @Sendable (Int64, Int64) async -> Void
    ) async throws -> DownloadTransferResult {
        let (step, total) = beginAttempt(request)

        defer { endAttempt() }

        var written = request.resumeFrom
        switch step {
        case let .succeed(bytes):
            written += try append(bytes, at: request.destination)
            await report(written, total, onProgress)
            // The same byte count twice: real transports do this, and the queue must merge it.
            await report(written, total, onProgress)
            signalSettled()
            // A `.succeed` step means "this transfer completes", so the total it reports is the
            // number of bytes it produced. The old fixture reported the unrelated `totalBytes`
            // field here, which modelled a short body as a success — the very defect
            // `testAShortTransferEndsFailedInsteadOfCompleted` now guards against.
            return DownloadTransferResult(statusCode: 200, bytesOnDisk: written, totalBytes: written)

        case let .gated(before, after, gate):
            written += try append(before, at: request.destination)
            await report(written, total, onProgress)
            await report(written, total, onProgress)
            signalSettled()
            try await gate.wait()
            written += try append(after, at: request.destination)
            await report(written, total, onProgress)
            return DownloadTransferResult(statusCode: 200, bytesOnDisk: written, totalBytes: written)

        case let .fail(bytes, error):
            written += try append(bytes, at: request.destination)
            await report(written, total, onProgress)
            signalSettled()
            throw error

        case let .truncated(bytes):
            written += try append(bytes, at: request.destination)
            await report(written, total, onProgress)
            signalSettled()
            return DownloadTransferResult(statusCode: 206, bytesOnDisk: written, totalBytes: total)
        }
    }

    /// Synchronous on purpose: `NSLock` is illegal to touch from an async context.
    private func beginAttempt(_ request: DownloadTransferRequest) -> (Step, Int64) {
        lock.lock()
        defer { lock.unlock() }
        let index = recordedCalls.count + 1
        recordedCalls.append(
            Call(
                index: index,
                url: request.url,
                resumeFrom: request.resumeFrom,
                destination: request.destination,
                allowsCellular: request.allowsCellular
            )
        )
        active += 1
        peak = max(peak, active)
        let step = index <= steps.count ? steps[index - 1] : .succeed(bytes: 0)
        return (step, totalBytes)
    }

    private func endAttempt() {
        lock.lock()
        active -= 1
        lock.unlock()
    }

    private func report(
        _ written: Int64,
        _ total: Int64,
        _ onProgress: @Sendable (Int64, Int64) async -> Void
    ) async {
        noteProgressReport()
        await onProgress(written, total)
    }

    private func noteProgressReport() {
        lock.lock()
        reports += 1
        lock.unlock()
    }

    private func signalSettled() {
        lock.lock()
        let ready = settledWaiters.filter { $0.threshold <= recordedCalls.count }
        settledWaiters.removeAll { $0.threshold <= recordedCalls.count }
        lock.unlock()
        for waiter in ready {
            waiter.continuation.resume()
        }
    }

    private func append(_ count: Int, at url: URL) throws -> Int64 {
        guard count > 0 else { return 0 }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x41, count: count))
        try handle.synchronize()
        return Int64(count)
    }
}

// MARK: - Tests

final class DownloadQueueConcurrencyTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-download-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Fixtures

    private func makeDownloader(
        maxConcurrent: Int,
        transport: ControlledTransport,
        notifier: any DownloadNotifier = NoOpDownloadNotifier.shared,
        maxAttempts: Int = 3
    ) -> Downloader {
        Downloader(
            config: DownloadConfig(
                downloadDirectory: directory,
                maxConcurrent: maxConcurrent,
                // No real backoff: a retry must be observable without waiting for it.
                retryPolicy: DownloadRetryPolicy(maxAttempts: maxAttempts, baseDelaySeconds: 0)
            ),
            notifier: notifier,
            transport: transport
        )
    }

    private func request(_ name: String) -> DownloadRequest {
        DownloadRequest(url: URL(string: "https://example.com/\(name)")!, fileName: name)
    }

    private func partURL(_ name: String) -> URL {
        directory.appendingPathComponent("\(name).part")
    }

    // MARK: - 4. A transport that returns normally with a short body

    /// Regression, found by the capability-matrix demo: `URLSession` delivers
    /// `didCompleteWithError(nil)` when the *connection* closes — which also happens when the peer
    /// dies, a proxy truncates the body, or the user pauses mid-flight. The transport therefore
    /// returns **normally** with fewer bytes than the total it declared. The queue used to treat
    /// any non-throwing return as success: it renamed the truncated `.part` into the destination
    /// and reported `.completed` with the full total, so a 12 KiB file was handed back as a
    /// finished 1 MiB download.
    func testAShortTransferEndsFailedInsteadOfCompleted() async throws {
        let transport = ControlledTransport(steps: [.truncated(bytes: 10)], totalBytes: 100)
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport, maxAttempts: 1)

        let task = await downloader.enqueue(request("big.bin"))
        await downloader.startAll()

        var thrown: (any Error)?
        do {
            _ = try await downloader.run(id: task.id)
        } catch {
            thrown = error
        }
        XCTAssertNotNil(thrown, "a 10-of-100-byte transfer must not resolve as a finished download")

        let settled = await downloader.task(id: task.id)
        guard case let .failed(error, bytes, total)? = settled?.state else {
            return XCTFail("expected .failed, got \(String(describing: settled?.state))")
        }
        guard case .truncated(expected: 100, actual: 10) = error else {
            return XCTFail("expected .truncated(expected: 100, actual: 10), got \(error)")
        }
        XCTAssertEqual(bytes, 10)
        XCTAssertEqual(total, 100)

        // Nothing that looks finished may be left behind: the destination must not exist, and the
        // partial bytes stay in `.part` where the next attempt can resume from them.
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("big.bin").path),
            "a truncated transfer must never be renamed into the destination"
        )
        XCTAssertEqual(Self.size(partURL("big.bin")), 10)
    }

    private static func size(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil ?? -1
    }

    // MARK: State predicates

    private func isQueued(_ state: DownloadState) -> Bool {
        if case .queued = state { return true }
        return false
    }

    private func isRunning(_ state: DownloadState) -> Bool {
        if case .running = state { return true }
        return false
    }

    private func isCompleted(_ state: DownloadState) -> Bool {
        if case .completed = state { return true }
        return false
    }

    // MARK: - 1. The cap

    func testMaxConcurrentCapsHowManyTransfersRunAtOnce() async throws {
        let gate = TestGate()
        let transport = ControlledTransport(steps: [
            .gated(before: 8, after: 0, gate: gate),
            .gated(before: 8, after: 0, gate: gate),
        ])
        let downloader = makeDownloader(maxConcurrent: 2, transport: transport)
        for name in ["a", "b", "c", "d", "e"] {
            await downloader.enqueue(request(name))
        }

        await downloader.startAll()

        // No suspension needed: every scheduling decision happens synchronously inside
        // `startAll`, so this is already the settled state, not a snapshot of a race.
        let scheduled = await downloader.allTasks
        XCTAssertEqual(scheduled.filter { isRunning($0.state) }.map(\.request.fileName), ["a", "b"])
        XCTAssertEqual(scheduled.filter { isQueued($0.state) }.map(\.request.fileName), ["c", "d", "e"])

        gate.open()
        _ = try await downloader.run(id: request("e").taskID)  // last in FIFO, so it finishes last

        let finished = await downloader.allTasks
        XCTAssertEqual(finished.filter { isCompleted($0.state) }.count, 5)
        XCTAssertEqual(transport.peakActive, 2, "maxConcurrent = 2 must never be exceeded")
    }

    // MARK: - 2. FIFO

    func testTheQueueIsFirstInFirstOut() async throws {
        let firstAttempt = TestGate()
        let transport = ControlledTransport(steps: [
            .gated(before: 4, after: 0, gate: firstAttempt),
            .succeed(bytes: 4),
            .succeed(bytes: 4),
        ])
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport)
        // Submitted in this order, so this is the order they must run in — not alphabetical.
        await downloader.enqueue(request("c"))
        await downloader.enqueue(request("a"))
        await downloader.enqueue(request("b"))

        await downloader.startAll()
        await transport.waitForAttempts(1)
        let running = await downloader.allTasks.filter { isRunning($0.state) }
        XCTAssertEqual(running.count, 1)

        firstAttempt.open()
        _ = try await downloader.run(id: request("b").taskID)

        XCTAssertEqual(transport.calls.map(\.url.lastPathComponent), ["c", "a", "b"])
        XCTAssertEqual(transport.peakActive, 1)
    }

    // MARK: - 3. Cancelling something that is still waiting

    func testCancelingAQueuedTaskNeverReachesTheTransport() async throws {
        let firstAttempt = TestGate()
        let transport = ControlledTransport(steps: [
            .gated(before: 4, after: 0, gate: firstAttempt),
            .succeed(bytes: 4),
            .succeed(bytes: 4),
        ])
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport)
        let a = await downloader.enqueue(request("a"))
        let b = await downloader.enqueue(request("b"))
        let c = await downloader.enqueue(request("c"))

        await downloader.startAll()
        await transport.waitForAttempts(1)  // a holds the only slot; b and c are waiting
        await downloader.cancel(id: b.id)

        firstAttempt.open()
        _ = try await downloader.run(id: c.id)

        // b never became a request: cancelling a queued task removes it from the queue, it does
        // not "cancel a transfer that then gets cleaned up".
        XCTAssertEqual(transport.calls.map(\.url.lastPathComponent), ["a", "c"])
        let canceled = await downloader.task(id: b.id)?.state
        guard case .canceled = canceled else {
            return XCTFail("expected .canceled, got \(String(describing: canceled))")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL("b").path))
        XCTAssertEqual(a.id, request("a").taskID)
    }

    // MARK: - 4. Pause frees the slot, resume keeps the offset

    func testPausingARunningTaskFreesTheSlotAndResumingKeepsTheByteOffset() async throws {
        let aAttempt = TestGate()
        let transport = ControlledTransport(steps: [
            .gated(before: 10, after: 0, gate: aAttempt),  // a, attempt 1: parks with 10 bytes on disk
            .succeed(bytes: 4),                            // b takes the slot a just gave up
            .succeed(bytes: 6),                            // a, attempt 2: must continue from byte 10
        ])
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport)
        let a = await downloader.enqueue(request("a"))
        let b = await downloader.enqueue(request("b"))

        await downloader.startAll()
        await transport.waitForAttempts(1)

        await downloader.pause(id: a.id)

        // The freed slot went straight to the next task — the observable difference between
        // "paused" and "still occupying a slot".
        await transport.waitForAttempts(2)
        XCTAssertEqual(transport.calls.map(\.url.lastPathComponent), ["a", "b"])

        let paused = await downloader.task(id: a.id)?.state
        guard case let .paused(bytes, _) = paused else {
            return XCTFail("expected .paused, got \(String(describing: paused))")
        }
        XCTAssertEqual(bytes, 10, "pausing must keep what the .part file already holds")

        _ = try await downloader.run(id: b.id)
        await downloader.resume(id: a.id)
        let resumed = try await downloader.run(id: a.id)

        XCTAssertEqual(transport.calls.count, 3)
        XCTAssertEqual(transport.calls[2].url.lastPathComponent, "a")
        XCTAssertEqual(transport.calls[2].resumeFrom, 10, "the resumed attempt must ask for Range: bytes=10-")
        XCTAssertEqual(try Data(contentsOf: resumed).count, 16)
        XCTAssertEqual(transport.peakActive, 1)
    }

    // MARK: - 5. Retry does not take a second slot and does not starve the queue

    func testARetryingTaskKeepsOneSlotAndStillLetsTheQueueDrain() async throws {
        let transport = ControlledTransport(steps: [
            .fail(bytes: 0, error: .http(code: 500)),
            .fail(bytes: 0, error: .http(code: 500)),
            .succeed(bytes: 4),
        ])
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport, maxAttempts: 2)
        let a = await downloader.enqueue(request("a"))
        let b = await downloader.enqueue(request("b"))

        await downloader.startAll()
        // b can only finish after a exhausted its attempts, so this await is the whole ordering
        // proof: a retrying task holds one slot, gives it back, and the queue keeps moving.
        _ = try await downloader.run(id: b.id)

        XCTAssertEqual(transport.calls.map(\.url.lastPathComponent), ["a", "a", "b"])
        XCTAssertEqual(transport.peakActive, 1, "a retry must never open a second transfer")

        let failed = await downloader.task(id: a.id)?.state
        guard case let .failed(error, _, _) = failed else {
            return XCTFail("expected .failed, got \(String(describing: failed))")
        }
        guard case let .http(code) = error else {
            return XCTFail("expected the last attempt's error, got \(error)")
        }
        XCTAssertEqual(code, 500)
    }

    // MARK: - 6/7. Summary + notifier coalescing

    func testDuplicateProgressReportsAreMergedIntoASingleNotification() async throws {
        let gate = TestGate()
        let transport = ControlledTransport(steps: [.gated(before: 10, after: 0, gate: gate)])
        let notifier = RecordingDownloadNotifier()
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport, notifier: notifier)
        let a = await downloader.enqueue(request("a"))
        await downloader.start(id: a.id)
        await transport.waitForAttempts(1)

        // Three *distinct* states have happened: "one waiting" (enqueue), "one running" (start),
        // "10%" (first progress). The transport sent two progress reports for the same byte count;
        // the duplicate describes a summary the host already has, so it must not produce a fourth.
        XCTAssertEqual(transport.progressReports, 2)
        XCTAssertEqual(notifier.summaries.count, 3)

        gate.open()
        _ = try await downloader.run(id: a.id)

        for (previous, next) in zip(notifier.summaries, notifier.summaries.dropFirst()) {
            XCTAssertNotEqual(previous, next, "the notifier must never see the same summary twice in a row")
        }
        // The queue went idle, so the notification is dismissed exactly once.
        XCTAssertEqual(notifier.clearCount, 1)
    }

    func testSummaryReportsHowManyTasksAreWaitingForASlot() async throws {
        let gate = TestGate()
        let transport = ControlledTransport(steps: [.gated(before: 4, after: 0, gate: gate)])
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport)
        for name in ["a", "b", "c"] {
            await downloader.enqueue(request(name))
        }

        await downloader.startAll()

        let summary = await downloader.summary
        XCTAssertEqual(summary.activeCount, 1)
        XCTAssertEqual(summary.queuedCount, 2, "waiting tasks must be visible in the summary")
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertTrue(summary.canPause)
        XCTAssertFalse(summary.canResume)

        gate.open()
        _ = try await downloader.run(id: request("c").taskID)
    }

    // MARK: - 8. Cancel cleans up and resolves waiters

    func testCancelDeletesThePartFileAndFailsAnyoneWaitingOnRun() async throws {
        let gate = TestGate()
        let transport = ControlledTransport(steps: [.gated(before: 12, after: 0, gate: gate)])
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport)
        let a = await downloader.enqueue(request("a"))

        let pendingRun = Task { try await downloader.run(id: a.id) }
        await transport.waitForAttempts(1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partURL("a").path))

        await downloader.cancel(id: a.id)

        do {
            _ = try await pendingRun.value
            XCTFail("a cancelled task must not report a finished file")
        } catch {
            guard case DownloadError.cancelled = error else {
                return XCTFail("expected .cancelled, got \(error)")
            }
        }
        let state = await downloader.task(id: a.id)?.state
        guard case .canceled = state else {
            return XCTFail("expected .canceled, got \(String(describing: state))")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL("a").path), "cancel must clean up the .part")
    }

    // MARK: - 9. Resume across a relaunch

    func testRunResumesAnExistingPartFileWithARangeRequest() async throws {
        let transport = ControlledTransport(steps: [.succeed(bytes: 8)])
        let downloader = makeDownloader(maxConcurrent: 2, transport: transport)
        // A `.part` file left by a previous launch.
        try Data(repeating: 7, count: 32).write(to: partURL("big"))

        let task = await downloader.enqueue(request("big"))
        guard case let .paused(bytes, _) = task.state else {
            return XCTFail("expected .paused, got \(task.state)")
        }
        XCTAssertEqual(bytes, 32)

        let finished = try await downloader.run(id: task.id)

        XCTAssertEqual(transport.calls.first?.resumeFrom, 32)
        XCTAssertEqual(try Data(contentsOf: finished).count, 40)
    }

    // MARK: - 10. A terminal task can be enqueued again

    func testEnqueueAfterCancelStartsAFreshTask() async throws {
        let transport = ControlledTransport()
        let downloader = makeDownloader(maxConcurrent: 1, transport: transport)
        let first = await downloader.enqueue(request("a"))
        await downloader.cancel(id: first.id)

        // A cancelled task is terminal: re-enqueueing the identical request must produce a runnable
        // task rather than handing back a dead one (Android's `handleEnqueue` does the same).
        let again = await downloader.enqueue(request("a"))
        XCTAssertEqual(again.id, first.id, "the id is still derived from url|fileName")
        guard case .queued = again.state else {
            return XCTFail("expected a fresh .queued task, got \(again.state)")
        }

        let finished = try await downloader.run(id: again.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: finished.path))
        XCTAssertEqual(transport.calls.count, 1)
    }
}
