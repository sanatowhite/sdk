import AppKitCommon
import AppKitNet
import Foundation

/// The queue. One actor owns every transfer so state transitions cannot interleave.
///
/// Shape mirrors Android `:downloadkit`'s `Downloader`, minus the parts iOS has no equivalent
/// for: no foreground service (a `NoOpDownloadNotifier` is the default), no WorkManager, no
/// notification permission the library can request on its own behalf.
public actor Downloader {
    private let config: DownloadConfig
    private let notifier: any DownloadNotifier
    private let metricsSink: (any NetworkMetricsSink)?
    private let delegate: DownloadDelegate
    private let session: URLSession
    private var tasks: [String: DownloadTask] = [:]
    private var running: Set<String> = []

    public init(
        config: DownloadConfig,
        notifier: any DownloadNotifier = NoOpDownloadNotifier.shared,
        metricsSink: (any NetworkMetricsSink)? = nil,
        sessionConfiguration: URLSessionConfiguration = .default
    ) {
        self.config = config
        self.notifier = notifier
        self.metricsSink = metricsSink
        let delegate = DownloadDelegate()
        self.delegate = delegate
        self.session = URLSession(
            configuration: sessionConfiguration,
            delegate: delegate,
            delegateQueue: nil
        )
    }

    /// Registers (or returns) a task. `id` is derived from the request, so an equivalent request
    /// resumes the same on-disk task rather than duplicating it.
    @discardableResult
    public func enqueue(_ request: DownloadRequest) -> DownloadTask {
        let id = request.taskID
        if let existing = tasks[id] { return existing }
        // A `.part` file from a previous launch means "resume", even before the transfer starts.
        let partURL = self.partURL(for: request)
        var state: DownloadState = .queued
        if let size = Self.fileSize(partURL), size > 0 {
            state = .paused(bytesDownloaded: size, totalBytes: -1)
        }
        let task = DownloadTask(id: id, request: request, state: state)
        tasks[id] = task
        return task
    }

    public func task(id: String) -> DownloadTask? { tasks[id] }

    public var allTasks: [DownloadTask] {
        tasks.values.sorted { lhs, rhs in
            if lhs.request.priority != rhs.request.priority {
                return lhs.request.priority > rhs.request.priority
            }
            return lhs.id < rhs.id
        }
    }

    /// Runs the transfer (resuming from the existing `.part` file when there is one).
    ///
    /// Returns the finished file's URL. Every failure is also reflected in `state`, so a caller
    /// that ignores the return value still sees what happened.
    @discardableResult
    public func run(id: String) async throws -> URL {
        guard let task = tasks[id] else { throw DownloadError.unexpectedResponse(httpCode: -1, detail: "unknown task \(id)") }
        guard !running.contains(id) else {
            throw DownloadError.unexpectedResponse(httpCode: -1, detail: "already running")
        }
        running.insert(id)
        defer { running.remove(id) }

        let request = task.request
        let destination = destinationURL(for: request)
        let partURL = self.partURL(for: request)
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var attempt = 0
        var lastError: (any Error)?
        let startedAt = DispatchTime.now().uptimeNanoseconds

        while attempt < config.retryPolicy.maxAttempts {
            attempt += 1
            let resumeFrom = Self.fileSize(partURL) ?? 0
            do {
                let total = try await transfer(
                    request: request,
                    partURL: partURL,
                    resumeFrom: resumeFrom
                )
                if let expected = request.sha256 {
                    let actual = try FileChecksum.sha256Hex(of: partURL)
                    guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                        throw DownloadError.checksumMismatch(expected: expected, actual: actual)
                    }
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    try? FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: partURL, to: destination)
                tasks[id]?.state = .completed(fileURL: destination, totalBytes: total)
                report(request: request, status: 200, startedAt: startedAt, failed: false)
                await notify()
                return destination
            } catch is CancellationError {
                tasks[id]?.state = .canceled
                await notify()
                throw DownloadError.cancelled
            } catch {
                lastError = error
                if let downloadError = error as? DownloadError {
                    if case .cancelled = downloadError { break }
                    // A checksum mismatch is not retryable: downloading the same bytes again
                    // produces the same mismatch unless the server content changed.
                    if case .checksumMismatch = downloadError { break }
                }
                let pauseState = DownloadState.paused(
                    bytesDownloaded: Self.fileSize(partURL) ?? 0,
                    totalBytes: -1
                )
                tasks[id]?.state = pauseState
                await notify()
                if attempt < config.retryPolicy.maxAttempts {
                    let delay = config.retryPolicy.delaySeconds(attempt: attempt)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }

        let finalError: DownloadError
        if let lastError {
            finalError = (lastError as? DownloadError)
                ?? .maxAttemptsExceeded(attempts: attempt, underlying: lastError)
        } else {
            finalError = .maxAttemptsExceeded(attempts: attempt, underlying: nil)
        }
        tasks[id]?.state = .failed(
            error: finalError,
            bytesDownloaded: Self.fileSize(partURL) ?? 0,
            totalBytes: -1
        )
        report(request: request, status: nil, startedAt: startedAt, failed: true)
        await notify()
        throw finalError
    }

    /// Stops an in-flight transfer, keeping the `.part` file for `run(id:)` to resume.
    public func pause(id: String) async {
        guard let task = tasks[id] else { return }
        let partURL = self.partURL(for: task.request)
        tasks[id]?.state = .paused(
            bytesDownloaded: Self.fileSize(partURL) ?? 0,
            totalBytes: -1
        )
        await notify()
    }

    /// Drops the task and its `.part` file — nothing left to resume.
    public func cancel(id: String) async {
        guard let task = tasks[id] else { return }
        try? FileManager.default.removeItem(at: partURL(for: task.request))
        tasks[id]?.state = .canceled
        await notify()
    }

    // MARK: - Internals

    private func transfer(
        request: DownloadRequest,
        partURL: URL,
        resumeFrom: Int64
    ) async throws -> Int64 {
        var urlRequest = URLRequest(url: request.url)
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if resumeFrom > 0 {
            urlRequest.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
        }

        let taskID = request.taskID
        delegate.onProgress(taskID) { [weak self] written, total in
            guard let self else { return }
            Task { await self.updateProgress(id: taskID, written: written, total: total) }
        }
        defer { delegate.clearHandlers(taskID) }

        let (tempURL, response) = try await delegate.download(
            session: session,
            request: urlRequest,
            identifier: taskID
        )
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1

        if resumeFrom > 0 {
            // 200 here means the server ignored the Range header and sent everything: appending
            // it to the partial file would corrupt the result, so fail loudly instead of
            // silently restarting (which is what the Android type's `UnexpectedResponse` is for).
            guard status == 206 else {
                throw DownloadError.unexpectedResponse(
                    httpCode: status,
                    detail: "resume requested from byte \(resumeFrom), expected 206"
                )
            }
            let handle = try FileHandle(forWritingTo: partURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: try Data(contentsOf: tempURL))
            try handle.synchronize()
            return (Self.fileSize(partURL) ?? resumeFrom)
        }

        guard (200...299).contains(status) else {
            throw DownloadError.http(code: status)
        }
        try? FileManager.default.removeItem(at: partURL)
        try FileManager.default.moveItem(at: tempURL, to: partURL)
        return Self.fileSize(partURL) ?? 0
    }

    private func updateProgress(id: String, written: Int64, total: Int64) async {
        guard var task = tasks[id] else { return }
        switch task.state {
        case .completed, .canceled:
            return
        case .queued, .running, .paused, .failed:
            task.state = .running(bytesDownloaded: written, totalBytes: total)
            tasks[id] = task
        }
        await notify()
    }

    private func notify() async {
        notifier.notifyProgress(DownloadSummary.make(from: allTasks))
    }

    private func destinationURL(for request: DownloadRequest) -> URL {
        (request.destinationDirectory ?? config.downloadDirectory)
            .appendingPathComponent(request.fileName)
    }

    private func partURL(for request: DownloadRequest) -> URL {
        destinationURL(for: request).appendingPathExtension("part")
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

    private static func fileSize(_ url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return (attributes[.size] as? NSNumber)?.int64Value
    }
}

/// Bridges `URLSessionDownloadTask` callbacks into `async`/`await` + progress.
///
/// A delegate is unavoidable: `URLSession.download(for:)` reports nothing until the transfer
/// finishes, and a download UI with no progress is not a download UI.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var progressHandlers: [String: (Int64, Int64) -> Void] = [:]
    private var finishHandlers: [String: (Result<(URL, URLResponse), any Error>) -> Void] = [:]
    private var identifierByTask: [Int: String] = [:]

    func onProgress(_ identifier: String, _ handler: @escaping (Int64, Int64) -> Void) {
        lock.lock()
        progressHandlers[identifier] = handler
        lock.unlock()
    }

    func clearHandlers(_ identifier: String) {
        lock.lock()
        progressHandlers.removeValue(forKey: identifier)
        finishHandlers.removeValue(forKey: identifier)
        identifierByTask = identifierByTask.filter { $0.value != identifier }
        lock.unlock()
    }

    func download(
        session: URLSession,
        request: URLRequest,
        identifier: String
    ) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: request)
            lock.lock()
            identifierByTask[task.taskIdentifier] = identifier
            var resumed = false
            finishHandlers[identifier] = { result in
                self.lock.lock()
                let alreadyResumed = resumed
                resumed = true
                self.lock.unlock()
                guard !alreadyResumed else { return }
                continuation.resume(with: result)
            }
            lock.unlock()
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.lock()
        let identifier = identifierByTask[downloadTask.taskIdentifier]
        let handler = identifier.flatMap { progressHandlers[$0] }
        lock.unlock()
        handler?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        let identifier = identifierByTask[downloadTask.taskIdentifier]
        let handler = identifier.flatMap { finishHandlers[$0] }
        lock.unlock()
        guard let handler else { return }
        // The temp file is deleted the moment this delegate method returns, so the copy has to
        // happen right here, not in the awaiting caller.
        let staged: URL
        do {
            staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("appkit-download-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            handler(.failure(DownloadError.io(error)))
            return
        }
        let response = downloadTask.response ?? URLResponse(
            url: downloadTask.currentRequest?.url ?? URL(fileURLWithPath: "/"),
            mimeType: nil,
            expectedContentLength: 0,
            textEncodingName: nil
        )
        handler(.success((staged, response)))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: any Error?
    ) {
        guard let error else { return }
        lock.lock()
        let identifier = identifierByTask[task.taskIdentifier]
        let handler = identifier.flatMap { finishHandlers[$0] }
        lock.unlock()
        handler?(.failure(DownloadError.network(error)))
    }
}
