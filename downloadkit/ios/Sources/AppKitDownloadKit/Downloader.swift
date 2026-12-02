import AppKitCommon
import AppKitNet
import Foundation

/// The queue. One actor owns every transfer so state transitions cannot interleave.
///
/// Shape mirrors Android `:downloadkit`'s `queue/DownloadQueue.kt`, minus the parts iOS has no
/// equivalent for: no foreground service (a `NoOpDownloadNotifier` is the default), no
/// WorkManager, no notification permission the library can request on its own behalf.
///
/// ## Concurrency (this is the part that used to be missing)
///
/// `DownloadConfig.maxConcurrent` is now **enforced**. Before the queue existed it was a stored
/// field nothing read: every `run(id:)` call transferred immediately, so N calls meant N parallel
/// transfers and `maxConcurrent` was a lie. Now at most `maxConcurrent` transfers run at once and
/// everything else waits its turn.
///
/// One concurrency slot == one entry in `workers`, so `workers.count` *is* the live slot count.
/// There is no `Semaphore`/`Mutex` alongside it: like the Android loop, only actor-isolated code
/// ever decides "start the next one", so comparing that count against the config is the whole
/// cap. `waiting` is the queue itself — a list of ids, appended in submission order, and the next
/// candidate is the highest `DownloadRequest.priority`, ties broken by submission order (exactly
/// Android's `scheduleNext`: `maxByOrNull { priority }` over a `LinkedHashMap`).
///
/// ## Phases
///
/// ```
///                    enqueue
///   (unknown) ────────────────► queued ──slot──► running ──transfer ok──► completed  (terminal)
///                                │  ▲             │   │
///                     pause()    │  │  resume()   │   │  retryable failure
///                                ▼  │  / start()  │   └──► running   (same slot, same FIFO
///                              paused ◄───────────┘        position, bounded by maxAttempts)
///                                │                 │
///                    cancel()    │                 │ cancel()
///                                ▼                 ▼
///                             canceled  (terminal — the `.part` file is deleted)
///                                ▲
///                        failed ─┘  (retries exhausted; `.part` kept for resume())
/// ```
///
/// Two transitions deserve a note:
///
/// - **A retrying transfer keeps its slot.** It does not go back to `queued`; it stays `running`
///   through its backoff and retries itself, so a retry can never open a second transfer, never
///   overtake anything, and never gets starved *by* the queue — it is bounded by
///   `DownloadRetryPolicy.maxAttempts` and releases the slot the moment it gives up (`failed`).
///   Android's `handleAttemptFailed` is explicit about the same thing.
/// - **Pausing a running transfer releases the slot immediately**, and the bytes already written
///   stay in the `.part` file. Because the next attempt re-reads that file's size to build its
///   `Range` header, pause/resume cannot lose the resume offset. Only `cancel` deletes it.
public actor Downloader {
    // MARK: - Stored state

    private let config: DownloadConfig
    private let notifier: any DownloadNotifier
    private let metricsSink: (any NetworkMetricsSink)?
    private let transport: any DownloadTransport

    /// Every known task, keyed by `DownloadRequest.taskID`.
    private var entries: [String: Entry] = [:]
    /// Ids waiting for a slot, in submission order. Holds only `.queued` entries.
    private var waiting: [String] = []
    /// One entry per occupied concurrency slot. `workers.count` is the cap's only counter.
    private var workers: [String: Task<Void, Never>] = [:]
    /// Callers parked in `run(id:)`, resumed when their task reaches a terminal phase.
    private var waiters: [String: [CheckedContinuation<URL, any Error>]] = [:]
    /// The last summary handed to the notifier — the coalescing key. See `publish()`.
    private var lastNotified: DownloadSummary?
    /// Submission counter, so "FIFO within a priority band" survives a `Dictionary`'s lack of order.
    private var nextSequence = 0

    public init(
        config: DownloadConfig,
        notifier: any DownloadNotifier = NoOpDownloadNotifier.shared,
        metricsSink: (any NetworkMetricsSink)? = nil,
        sessionConfiguration: URLSessionConfiguration = .default,
        transport: (any DownloadTransport)? = nil
    ) {
        self.config = config
        self.notifier = notifier
        self.metricsSink = metricsSink
        self.transport = transport ?? URLSessionDownloadTransport(configuration: sessionConfiguration)
    }

    // MARK: - Registration

    /// Registers (or returns) a task. `id` is derived from the request, so an equivalent request
    /// resumes the same on-disk task rather than duplicating it.
    ///
    /// Registering does **not** start a transfer — call `start(id:)`/`startAll()`/`run(id:)` for
    /// that. That split is why `enqueue` can still report "there is a `.part` file, you are
    /// resumable" before anything touches the network.
    ///
    /// A task that already reached a terminal phase (`completed`/`canceled`) is replaced by a
    /// fresh `queued` entry, matching Android's `handleEnqueue` — otherwise a cancelled request
    /// could never be enqueued again.
    @discardableResult
    public func enqueue(_ request: DownloadRequest) -> DownloadTask {
        let id = request.taskID
        // A `fileName` that is a path can only ever produce a write outside the download
        // directory, so it is refused here — before a single path is resolved or a byte is
        // scheduled. Android throws from `DownloadRequest.init`; a public Swift `struct` cannot, so
        // the queue turns it into a visible `.failed` instead. (Same rule: `FileNamePolicy`.)
        if DownloadFileNamePolicy.violation(request.fileName) != nil {
            let refused = Entry(
                request: request,
                phase: .failed,
                bytesDownloaded: 0,
                totalBytes: -1,
                lastError: .invalidFileName(request.fileName),
                generation: 0,
                sequence: nextSequence
            )
            nextSequence += 1
            entries[id] = refused
            publish()
            return publicTask(id: id, entry: refused)
        }
        if let existing = entries[id], !existing.phase.isTerminal {
            return publicTask(id: id, entry: existing)
        }
        var entry = Entry(
            request: request,
            phase: .queued,
            bytesDownloaded: 0,
            totalBytes: -1,
            lastError: nil,
            generation: 0,
            sequence: nextSequence
        )
        nextSequence += 1
        // A `.part` file from a previous launch means "resume", even before the transfer starts.
        if let partURL = partURL(for: request), let resumedBytes = Self.fileSize(partURL), resumedBytes > 0 {
            entry.phase = .paused
            entry.bytesDownloaded = resumedBytes
        }
        entries[id] = entry
        publish()
        return publicTask(id: id, entry: entry)
    }

    public func task(id: String) -> DownloadTask? {
        entries[id].map { publicTask(id: id, entry: $0) }
    }

    /// Every known task: `priority` descending, ties by submission order (the same order the
    /// scheduler uses, so "the first row is the next thing to run" holds).
    public var allTasks: [DownloadTask] {
        entries
            .sorted { lhs, rhs in
                if lhs.value.request.priority != rhs.value.request.priority {
                    return lhs.value.request.priority > rhs.value.request.priority
                }
                return lhs.value.sequence < rhs.value.sequence
            }
            .map { publicTask(id: $0.key, entry: $0.value) }
    }

    /// The queue's current shape, as the notifier last saw it.
    public var summary: DownloadSummary {
        DownloadSummary.make(from: allTasks)
    }

    // MARK: - Driving the queue

    /// Submits a task to the queue without waiting for it to finish.
    ///
    /// `.paused`/`.failed` are re-queued (same as `resume(id:)`); `queued` is a no-op beyond a
    /// `pump()`; `running` and terminal phases are no-ops.
    public func start(id: String) async {
        submit(id: id)
    }

    /// Submits every known task that isn't already running or terminal, in submission order.
    public func startAll() async {
        for entry in entries.values.sorted(by: { $0.sequence < $1.sequence }) {
            submit(id: entry.request.taskID)
        }
    }

    /// Re-queues a `paused` or `failed` task (`DownloadState.Queued` until a slot frees up).
    ///
    /// This is the "resume" half of pause/resume; the byte offset is not something the caller
    /// supplies — the queue reads it back from the `.part` file, which is why a paused transfer
    /// continues with a `Range` request instead of restarting.
    public func resume(id: String) async {
        guard let entry = entries[id] else { return }
        switch entry.phase {
        case .paused, .failed:
            submit(id: id)
        case .queued, .running, .completed, .canceled:
            return
        }
    }

    /// Runs the transfer to completion, going through the queue's concurrency cap.
    ///
    /// Returns the finished file's URL. Every failure is also reflected in `state`, so a caller
    /// that ignores the return value still sees what happened.
    ///
    /// Concurrent calls for the *same* id no longer throw "already running": they all park on the
    /// same terminal phase and get the same answer (previously the second call failed). A task
    /// paused while someone is waiting stays parked — resume it and the wait continues, cancel it
    /// and the wait returns `.cancelled`.
    @discardableResult
    public func run(id: String) async throws -> URL {
        guard entries[id] != nil else {
            throw DownloadError.unexpectedResponse(httpCode: -1, detail: "unknown task \(id)")
        }
        if let outcome = terminalOutcome(id: id) {
            return try outcome.get()
        }
        submit(id: id)
        return try await withCheckedThrowingContinuation { continuation in
            waiters[id, default: []].append(continuation)
        }
    }

    // MARK: - Pause / cancel

    /// Stops a `running` or `queued` task, keeping the `.part` file for `resume(id:)` to continue.
    ///
    /// For a running transfer the slots are released only after the cancelled worker has actually
    /// unwound: two attempts appending to the same `.part` file at once is the one corruption this
    /// queue must never allow. That wait happens off the actor (it awaits the worker's task), so it
    /// does not block other transitions.
    public func pause(id: String) async {
        guard let entry = entries[id] else { return }
        switch entry.phase {
        case .queued:
            waiting.removeAll { $0 == id }
            guard var current = entries[id], current.phase == .queued else { return }
            current.phase = .paused
            current.generation += 1
            current.bytesDownloaded = partURL(for: current.request).flatMap(Self.fileSize) ?? current.bytesDownloaded
            entries[id] = current
            publish()
            pump()
        case .running:
            await stopWorker(id: id)
            // The worker may have finished the transfer while the cancellation was in flight; in
            // that case its terminal phase wins and there is nothing to pause.
            guard var current = entries[id], current.phase == .running else { return }
            current.phase = .paused
            current.generation += 1
            current.bytesDownloaded = partURL(for: current.request).flatMap(Self.fileSize) ?? current.bytesDownloaded
            entries[id] = current
            publish()
            pump()
        case .paused, .failed, .completed, .canceled:
            return
        }
    }

    /// Drops the task and its `.part` file — nothing left to resume, unlike `pause`.
    public func cancel(id: String) async {
        guard let entry = entries[id], !entry.phase.isTerminal else { return }
        waiting.removeAll { $0 == id }
        await stopWorker(id: id)
        guard var current = entries[id], !current.phase.isTerminal else { return }
        // Delete only once no worker can be writing to it any more (see `stopWorker`).
        if let partURL = partURL(for: current.request) {
            try? FileManager.default.removeItem(at: partURL)
        }
        current.phase = .canceled
        current.generation += 1
        current.bytesDownloaded = 0
        current.totalBytes = -1
        current.lastError = nil
        entries[id] = current
        resolveWaiters(id: id, with: .failure(DownloadError.cancelled))
        publish()
        pump()
    }

    public func cancelAll() async {
        let pending = entries
            .filter { !$0.value.phase.isTerminal }
            .sorted { $0.value.sequence < $1.value.sequence }
            .map(\.key)
        for id in pending {
            await cancel(id: id)
        }
    }

    // MARK: - Scheduling

    /// Submits one id. Never awaits, so callers stay atomic with respect to the actor.
    private func submit(id: String) {
        guard var entry = entries[id] else { return }
        switch entry.phase {
        case .queued:
            if !waiting.contains(id) {
                waiting.append(id)
            }
        case .paused, .failed:
            entry.phase = .queued
            entries[id] = entry
            if !waiting.contains(id) {
                waiting.append(id)
            }
            publish()
        case .running, .completed, .canceled:
            return
        }
        pump()
    }

    /// Fills every free slot. The only place a worker is ever created.
    private func pump() {
        while workers.count < config.maxConcurrent {
            guard let id = nextCandidate() else { return }
            let occupied = workers.count
            startWorker(id: id)
            // Defensive: if a future edit ever makes `startWorker` bail without taking a slot,
            // the loop below would spin forever *inside an actor* — an unkillable hang — so bail
            // out on "no progress" instead.
            if workers.count == occupied { return }
        }
    }

    /// Highest priority wins; ties keep submission order because `waiting` is append-ordered and
    /// only a *strictly* greater priority replaces the current best.
    private func nextCandidate() -> String? {
        var best: String?
        var bestPriority = Int.min
        for id in waiting {
            guard let entry = entries[id], entry.phase == .queued else { continue }
            if entry.request.priority > bestPriority {
                best = id
                bestPriority = entry.request.priority
            }
        }
        return best
    }

    private func startWorker(id: String) {
        guard var entry = entries[id], entry.phase == .queued else { return }
        waiting.removeAll { $0 == id }
        entry.phase = .running
        entry.generation += 1
        let generation = entry.generation
        entries[id] = entry

        let request = entry.request
        // `enqueue` refuses a request that resolves outside the directory, so this can only be nil if
        // a host built an `Entry` some other way — refuse loudly instead of writing somewhere else.
        guard let destination = destinationURL(for: request), let partURL = partURL(for: request) else {
            entry.phase = .failed
            entry.lastError = .invalidFileName(request.fileName)
            entries[id] = entry
            publish()
            return
        }
        let retryPolicy = config.retryPolicy
        // "May this attempt use cellular?" is decided here, once per attempt, and carried on the
        // transfer request so an injected transport honours it too.
        let allowsCellular = request.allowsMeteredNetwork && config.allowsCellular
        let transport = self.transport

        workers[id] = Task { [weak self] in
            guard let self else { return }
            await self.runWorker(
                id: id,
                generation: generation,
                request: request,
                partURL: partURL,
                destination: destination,
                retryPolicy: retryPolicy,
                allowsCellular: allowsCellular,
                transport: transport
            )
        }
        publish()
    }

    /// Cancels a worker and waits for it to unwind. `await` releases the actor, so the worker can
    /// reach its own cleanup while this is suspended.
    private func stopWorker(id: String) async {
        guard let worker = workers.removeValue(forKey: id) else { return }
        worker.cancel()
        await worker.value
    }

    // MARK: - The worker (off the actor; touches state only through the methods below)

    /// One transfer, with its own local retry budget — mirroring Android's `runWorker`, which owns
    /// `attempt`/`resume` locally and talks to the loop only through events.
    private nonisolated func runWorker(
        id: String,
        generation: Int,
        request: DownloadRequest,
        partURL: URL,
        destination: URL,
        retryPolicy: DownloadRetryPolicy,
        allowsCellular: Bool,
        transport: any DownloadTransport
    ) async {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var attempt = 0
        var lastError: DownloadError?

        while attempt < retryPolicy.maxAttempts {
            if Task.isCancelled {
                await abandonWorker(id: id, generation: generation)
                return
            }
            attempt += 1
            // Recomputed every attempt (not cached): a pause between attempts must not lose the
            // offset the `.part` file already holds.
            let resumeFrom = Self.fileSize(partURL) ?? 0
            let transferRequest = DownloadTransferRequest(
                url: request.url,
                headers: request.headers,
                resumeFrom: resumeFrom,
                destination: partURL,
                allowsCellular: allowsCellular
            )
            do {
                let result = try await transport.transfer(transferRequest) { written, total in
                    await applyProgress(id: id, generation: generation, written: written, total: total)
                }

                if let expected = request.sha256 {
                    let actual = try FileChecksum.sha256Hex(of: partURL)
                    guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                        // Not retryable: the same bytes would mismatch again.
                        await finishFailed(
                            id: id,
                            generation: generation,
                            request: request,
                            error: .checksumMismatch(expected: expected, actual: actual),
                            bytes: result.bytesOnDisk,
                            total: result.totalBytes,
                            startedAt: startedAt
                        )
                        return
                    }
                }

                // A cancelled transfer can also come back *without throwing* — `URLSession`
                // completes with `didCompleteWithError(nil)` when the task is cancelled — so the
                // cancellation check has to run before the completeness check below, otherwise a
                // user's `pause()` would be reported as a truncated (failed) download instead of a
                // paused one.
                if Task.isCancelled {
                    await abandonWorker(id: id, generation: generation)
                    return
                }

                // A transport returning *without throwing* is not proof of a complete body:
                // `URLSessionDownloadTransport` calls completion with `didCompleteWithError(nil)`
                // whenever the connection closes, and that includes a peer that died, a proxy that
                // truncated the response, and a transfer cancelled mid-flight. The only thing that
                // proves completeness is the byte count. Without this check the queue renamed a
                // 12 KiB `.part` into the destination and reported `.completed(totalBytes: 1 MiB)`
                // — the demo matrix caught it, a unit test would have too if it had existed first.
                if result.totalBytes >= 0, result.bytesOnDisk != result.totalBytes {
                    await finishFailed(
                        id: id,
                        generation: generation,
                        request: request,
                        error: .truncated(expected: result.totalBytes, actual: result.bytesOnDisk),
                        bytes: result.bytesOnDisk,
                        total: result.totalBytes,
                        startedAt: startedAt
                    )
                    return
                }

                await finishCompleted(
                    id: id,
                    generation: generation,
                    request: request,
                    destination: destination,
                    partURL: partURL,
                    totalBytes: result.totalBytes >= 0 ? result.totalBytes : result.bytesOnDisk,
                    startedAt: startedAt
                )
                return
            } catch {
                if Task.isCancelled || Self.isCancellation(error) {
                    await abandonWorker(id: id, generation: generation)
                    return
                }
                let downloadError = Self.classify(error)
                lastError = downloadError
                if attempt >= retryPolicy.maxAttempts {
                    break
                }
                // Stays `.running` on purpose: the slot is held through the backoff, so a retry
                // can never briefly double the concurrency or jump the queue.
                await noteRetry(
                    id: id,
                    generation: generation,
                    error: downloadError,
                    bytes: Self.fileSize(partURL) ?? 0,
                    total: -1
                )
                let delay = retryPolicy.delaySeconds(attempt: attempt)
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }

        await finishFailed(
            id: id,
            generation: generation,
            request: request,
            error: lastError ?? .maxAttemptsExceeded(attempts: attempt, underlying: nil),
            bytes: Self.fileSize(partURL) ?? 0,
            total: -1,
            startedAt: startedAt
        )
    }

    // MARK: - Worker → state (actor-isolated; every one is generation-guarded)

    private func applyProgress(id: String, generation: Int, written: Int64, total: Int64) {
        guard var entry = entries[id], entry.generation == generation, entry.phase == .running else {
            return
        }
        entry.bytesDownloaded = written
        if total > 0 {
            entry.totalBytes = total
        }
        entries[id] = entry
        publish()
    }

    private func noteRetry(id: String, generation: Int, error: DownloadError, bytes: Int64, total: Int64) {
        guard var entry = entries[id], entry.generation == generation, entry.phase == .running else {
            return
        }
        entry.lastError = error
        entry.bytesDownloaded = bytes
        if total > 0 {
            entry.totalBytes = total
        }
        entries[id] = entry
        publish()
    }

    private func finishCompleted(
        id: String,
        generation: Int,
        request: DownloadRequest,
        destination: URL,
        partURL: URL,
        totalBytes: Int64,
        startedAt: UInt64
    ) async {
        guard var entry = entries[id], entry.generation == generation, entry.phase == .running else {
            return
        }
        do {
            try Self.publish(partURL: partURL, destination: destination)
        } catch {
            await finishFailed(
                id: id,
                generation: generation,
                request: request,
                error: .io(error),
                bytes: Self.fileSize(partURL) ?? 0,
                total: totalBytes,
                startedAt: startedAt
            )
            return
        }
        entry.phase = .completed(fileURL: destination)
        entry.bytesDownloaded = totalBytes
        entry.totalBytes = totalBytes
        entry.lastError = nil
        entries[id] = entry
        workers[id] = nil
        resolveWaiters(id: id, with: .success(destination))
        report(request: request, status: 200, startedAt: startedAt, failed: false)
        publish()
        pump()
    }

    private func finishFailed(
        id: String,
        generation: Int,
        request: DownloadRequest,
        error: DownloadError,
        bytes: Int64,
        total: Int64,
        startedAt: UInt64
    ) async {
        guard var entry = entries[id], entry.generation == generation, entry.phase == .running else {
            return
        }
        entry.phase = .failed
        entry.lastError = error
        entry.bytesDownloaded = bytes
        if total > 0 {
            entry.totalBytes = total
        }
        entries[id] = entry
        workers[id] = nil
        resolveWaiters(id: id, with: .failure(error))
        report(request: request, status: nil, startedAt: startedAt, failed: true)
        publish()
        pump()
    }

    /// A worker that stopped without reaching a terminal phase (its task was cancelled). Whoever
    /// cancelled it (`pause`/`cancel`) sets the final phase right after; if the generation still
    /// matches, this leaves a resumable `.paused` in the meantime so the task can never be stranded
    /// in `.running` with no worker.
    private func abandonWorker(id: String, generation: Int) {
        guard let entry = entries[id], entry.generation == generation else { return }
        if entry.phase == .running {
            var updated = entry
            updated.phase = .paused
            updated.bytesDownloaded = partURL(for: entry.request).flatMap(Self.fileSize) ?? entry.bytesDownloaded
            entries[id] = updated
        }
        workers[id] = nil
        publish()
        pump()
    }

    // MARK: - Waiting

    private func terminalOutcome(id: String) -> Result<URL, Error>? {
        guard let entry = entries[id] else { return nil }
        switch entry.phase {
        case let .completed(fileURL):
            return .success(fileURL)
        case .canceled:
            return .failure(DownloadError.cancelled)
        case .failed:
            return .failure(entry.lastError ?? .maxAttemptsExceeded(attempts: 0, underlying: nil))
        case .queued, .running, .paused:
            return nil
        }
    }

    private func resolveWaiters(id: String, with outcome: Result<URL, Error>) {
        guard let parked = waiters.removeValue(forKey: id) else { return }
        for continuation in parked {
            continuation.resume(with: outcome)
        }
    }

    // MARK: - Notification

    /// Hands the queue's shape to the notifier, **coalesced**: an identical consecutive summary is
    /// dropped. Queueing makes this necessary — a task finishing frees a slot *and* starts the
    /// next one, which without coalescing would fire two notifications for a state the user never
    /// sees, and progress callbacks routinely report the same byte count twice.
    private func publish() {
        let summary = DownloadSummary.make(from: allTasks)
        guard summary != lastNotified else { return }
        lastNotified = summary
        if summary.activeCount == 0, summary.queuedCount == 0, !summary.canResume {
            // Nothing running, nothing waiting, nothing resumable: dismiss.
            notifier.clear()
        } else {
            notifier.notifyProgress(summary)
        }
    }

    // MARK: - Paths / metrics / misc

    /// Where this request's finished file lands, or `nil` when the request cannot name a file inside
    /// the download directory.
    ///
    /// `URL.appendingPathComponent` does not normalise `..`, so `fileName: "../x"` used to resolve
    /// outside the directory — and `partURL` (the `.part` file plus its resume offset) followed it
    /// there. `DownloadFileNamePolicy` refuses those names up front; the containment check here is
    /// the second half of the same rule, and the reason this returns an optional rather than a URL.
    private func destinationURL(for request: DownloadRequest) -> URL? {
        let base = request.destinationDirectory ?? config.downloadDirectory
        guard DownloadFileNamePolicy.isValid(request.fileName) else { return nil }
        let root = base.standardizedFileURL
        let candidate = root.appendingPathComponent(request.fileName).standardizedFileURL
        guard candidate.deletingLastPathComponent().path == root.path else { return nil }
        return candidate
    }

    private func partURL(for request: DownloadRequest) -> URL? {
        destinationURL(for: request)?.appendingPathExtension("part")
    }

    private func publicTask(id: String, entry: Entry) -> DownloadTask {
        DownloadTask(id: id, request: entry.request, state: entry.publicState)
    }

    private func report(
        request: DownloadRequest,
        status: Int?,
        startedAt: UInt64,
        failed: Bool
    ) {
        guard let metricsSink else { return }
        let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
        metricsSink.onRequestCompleted(
            NetworkRequestMetrics(
                routeTemplate: "DOWNLOAD \(request.fileName)",
                method: "GET",
                httpStatus: status,
                totalMillis: Int64(elapsed / 1_000_000),
                failed: failed
            )
        )
    }

    private static func classify(_ error: any Error) -> DownloadError {
        if let downloadError = error as? DownloadError {
            return downloadError
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain ? .network(error) : .io(error)
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    private static func fileSize(_ url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return (attributes[.size] as? NSNumber)?.int64Value
    }

    /// Moves the `.part` file onto [destination] **atomically**, never "delete the old file first".
    ///
    /// `removeItem` + `moveItem` has a window where the destination does not exist, and dies in it
    /// if the process is killed — leaving no file at all where a complete previous download used to
    /// be. `rename(2)` is the same primitive Android's `File.renameTo` lands on (POSIX `rename`):
    /// the destination is replaced in one step, or it keeps its old contents.
    private static func publish(partURL: URL, destination: URL) throws {
        // A 0-byte body (or a transport that returned without touching the file) still has to end
        // up as a file: downloading an empty resource is a success, not an I/O failure.
        if !FileManager.default.fileExists(atPath: partURL.path) {
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        }
        let status = partURL.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                rename(from, to)
            }
        }
        guard status == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSFilePathErrorKey: destination.path]
            )
        }
    }

    // MARK: - Internal model

    private enum Phase: Equatable {
        case queued
        case running
        case paused
        case failed
        case completed(fileURL: URL)
        case canceled

        /// `completed`/`canceled` only. `.failed` is retryable, so it is *not* terminal here.
        var isTerminal: Bool {
            switch self {
            case .completed, .canceled: return true
            case .queued, .running, .paused, .failed: return false
            }
        }
    }

    private struct Entry {
        let request: DownloadRequest
        var phase: Phase
        var bytesDownloaded: Int64
        var totalBytes: Int64
        var lastError: DownloadError?
        /// Bumped whenever the entry is handed to a new worker or torn down. A worker event whose
        /// generation no longer matches is stale and must be ignored — same technique as
        /// `Entry.generation` in Android's queue.
        var generation: Int
        let sequence: Int

        var publicState: DownloadState {
            switch phase {
            case .queued:
                return .queued
            case .running:
                return .running(bytesDownloaded: bytesDownloaded, totalBytes: totalBytes)
            case .paused:
                return .paused(bytesDownloaded: bytesDownloaded, totalBytes: totalBytes)
            case .failed:
                return .failed(
                    error: lastError ?? .maxAttemptsExceeded(attempts: 0, underlying: nil),
                    bytesDownloaded: bytesDownloaded,
                    totalBytes: totalBytes
                )
            case let .completed(fileURL):
                return .completed(fileURL: fileURL, totalBytes: totalBytes)
            case .canceled:
                return .canceled
            }
        }
    }
}
