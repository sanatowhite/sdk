import Foundation

/// One transfer attempt, resolved by the queue.
///
/// The contract is deliberately narrow — "append the body of this request to this file, tell me
/// how it went" — because that is the whole surface the Android engine
/// (`engine/DownloadEngine.kt`) has, and because it is the seam that makes the queue's
/// concurrency testable without a network: a test transport can park on a gate, write a fixed
/// number of bytes, and fail on demand.
public struct DownloadTransferRequest: Sendable {
    public let url: URL
    public let headers: [String: String]
    /// Bytes already committed to `destination`. Non-zero means "send `Range: bytes=<n>-` and
    /// **append**"; a transport must never truncate the file in that case.
    public let resumeFrom: Int64
    /// The `.part` file the body is appended to.
    ///
    /// The queue — not the transport — owns the checksum, the final rename and the resume
    /// bookkeeping, so a transport only ever has to know "append bytes here".
    public let destination: URL
    /// Whether this attempt may use a cellular interface.
    ///
    /// The queue derives it per attempt from `DownloadRequest.allowsMeteredNetwork &&
    /// DownloadConfig.allowsCellular`; `URLSessionDownloadTransport` turns it into
    /// `URLSessionConfiguration.allowsCellularAccess`, which the OS enforces. Carried on the request
    /// (rather than read off the transport) so an injected transport can honour it too, and so the
    /// rule stays "the queue decides, the transport applies".
    public let allowsCellular: Bool

    public init(
        url: URL,
        headers: [String: String],
        resumeFrom: Int64,
        destination: URL,
        allowsCellular: Bool = true
    ) {
        self.url = url
        self.headers = headers
        self.resumeFrom = resumeFrom
        self.destination = destination
        self.allowsCellular = allowsCellular
    }
}

public struct DownloadTransferResult: Sendable {
    /// The HTTP status this attempt got. A resumed request that comes back `200` must be
    /// rejected by the transport with `DownloadError.unexpectedResponse` — appending a full body
    /// onto a partial file corrupts the result silently, which is the failure mode the Android
    /// type's `UnexpectedResponse` exists to prevent.
    public let statusCode: Int
    /// Bytes in `destination` when the attempt finished (including anything `resumeFrom` left there).
    public let bytesOnDisk: Int64
    /// Server-declared size of the *complete* file, `-1` when the server didn't say.
    public let totalBytes: Int64

    public init(statusCode: Int, bytesOnDisk: Int64, totalBytes: Int64) {
        self.statusCode = statusCode
        self.bytesOnDisk = bytesOnDisk
        self.totalBytes = totalBytes
    }
}

/// How bytes physically get onto disk. Injectable so the queue can be tested deterministically.
///
/// Mirrors `:downloadkit`'s `engine/DownloadEngine.kt`: one call = one attempt. The queue owns
/// attempts, backoff and slot accounting; the transport owns HTTP and the append.
public protocol DownloadTransport: Sendable {
    /// Performs one attempt.
    ///
    /// - Parameter onProgress: called with `(bytesOnDisk, totalBytes)`; `totalBytes` is `-1`
    ///   while unknown. `await`-ing it is intentional: it lets the queue coalesce and order
    ///   progress updates without spawning a task per chunk. A transport must not call this
    ///   concurrently with itself.
    /// - Throws: `CancellationError` (or any error) when the surrounding task is cancelled —
    ///   the queue cancels the worker task to pause or cancel a transfer.
    func transfer(
        _ request: DownloadTransferRequest,
        onProgress: @Sendable (Int64, Int64) async -> Void
    ) async throws -> DownloadTransferResult
}

/// The real transport: one `URLSession` per attempt, body streamed straight into the `.part` file.
///
/// **Why `URLSessionDataTask` + a delegate instead of `URLSession.downloadTask`** (what this
/// module used before the queue existed): a download task only hands over its bytes once the
/// transfer has *finished*, so a paused or cancelled transfer leaves nothing on disk and the
/// next attempt restarts from byte 0. Streaming with a data delegate writes each chunk
/// immediately, which is what makes "pause, then resume with `Range`" actually preserve bytes —
/// the same property OkHttp gives the Android engine for free.
///
/// One session per attempt is a deliberate simplification: it costs one TLS handshake per
/// attempt (not per chunk) and buys a self-contained delegate with no cross-transfer state to
/// leak. `invalidateAndCancel()` in the `defer` releases both.
public final class URLSessionDownloadTransport: DownloadTransport {
    private let configuration: URLSessionConfiguration

    public init(configuration: URLSessionConfiguration = .default) {
        self.configuration = configuration
    }

    /// The configuration one attempt actually runs with.
    ///
    /// `DownloadRequest.allowsMeteredNetwork` / `DownloadConfig.allowsCellular` are not advisory
    /// flags: `allowsCellularAccess` is enforced by the system's networking stack, so "only on
    /// Wi-Fi" becomes a real constraint instead of a field nothing read. Derived per attempt (a
    /// `copy()` per session, not a mutation of the injected base) so two tasks with different
    /// policies never share one session.
    func sessionConfiguration(for request: DownloadTransferRequest) -> URLSessionConfiguration {
        let derived = (configuration.copy() as? URLSessionConfiguration) ?? configuration
        derived.allowsCellularAccess = request.allowsCellular
        return derived
    }

    public func transfer(
        _ request: DownloadTransferRequest,
        onProgress: @Sendable (Int64, Int64) async -> Void
    ) async throws -> DownloadTransferResult {
        var urlRequest = URLRequest(url: request.url)
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if request.resumeFrom > 0 {
            urlRequest.setValue("bytes=\(request.resumeFrom)-", forHTTPHeaderField: "Range")
        }

        let receiver = DownloadChunkReceiver(expectedURL: request.url)
        let session = URLSession(configuration: sessionConfiguration(for: request), delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let stream = receiver.makeStream()
        let task = session.dataTask(with: urlRequest)
        receiver.attach(task)
        task.resume()

        var handle: FileHandle?
        defer { try? handle?.close() }

        var written = request.resumeFrom
        var total: Int64 = -1
        var statusCode = -1

        for try await event in stream {
            // Chunk-boundary cancellation: `pause`/`cancel` cancel the worker task, and the next
            // chunk (or the task's own cancellation) ends this loop promptly.
            try Task.checkCancellation()
            switch event {
            case let .response(response):
                let http = response as? HTTPURLResponse
                statusCode = http?.statusCode ?? -1
                try Self.validate(statusCode: statusCode, http: http, resumeFrom: request.resumeFrom)
                total = Self.totalBytes(http: http, resumeFrom: request.resumeFrom)
                handle = try Self.openHandlingTruncation(at: request.destination, resuming: request.resumeFrom > 0)
            case let .chunk(data):
                guard let handle else {
                    throw DownloadError.unexpectedResponse(
                        httpCode: statusCode,
                        detail: "received a body chunk before the response head"
                    )
                }
                try handle.write(contentsOf: data)
                written += Int64(data.count)
                await onProgress(written, total)
            }
        }

        guard statusCode > 0 else {
            throw DownloadError.unexpectedResponse(httpCode: statusCode, detail: "no response")
        }
        try handle?.synchronize()
        return DownloadTransferResult(statusCode: statusCode, bytesOnDisk: written, totalBytes: total)
    }

    // MARK: - Response head

    private static func validate(statusCode: Int, http: HTTPURLResponse?, resumeFrom: Int64) throws {
        guard resumeFrom > 0 else {
            guard (200...299).contains(statusCode) else {
                throw DownloadError.http(code: statusCode)
            }
            return
        }
        guard statusCode == 206 else {
            throw DownloadError.unexpectedResponse(
                httpCode: statusCode,
                detail: "resume requested from byte \(resumeFrom), expected 206"
            )
        }
        // A 206 whose range starts somewhere else would append the wrong bytes at the wrong
        // offset — still a 206, still corrupt. Only checkable when the header is present.
        if let contentRange = http?.value(forHTTPHeaderField: "Content-Range"),
           let parsed = parseContentRange(contentRange),
           parsed.start != resumeFrom {
            throw DownloadError.unexpectedResponse(
                httpCode: statusCode,
                detail: "Content-Range starts at \(parsed.start), asked for \(resumeFrom)"
            )
        }
    }

    private static func totalBytes(http: HTTPURLResponse?, resumeFrom: Int64) -> Int64 {
        if resumeFrom > 0,
           let contentRange = http?.value(forHTTPHeaderField: "Content-Range"),
           let parsed = parseContentRange(contentRange),
           parsed.total > 0 {
            return parsed.total
        }
        let length = http?.expectedContentLength ?? -1
        guard length > 0 else { return -1 }
        return resumeFrom > 0 ? resumeFrom + length : length
    }

    /// Parses `bytes 100-999/1000`. `total` is `-1` for `bytes 100-999/*`.
    static func parseContentRange(_ value: String) -> (start: Int64, total: Int64)? {
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/", maxSplits: 1)
        guard rangeAndTotal.count == 2 else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2, let start = Int64(bounds[0].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        let total = Int64(rangeAndTotal[1].trimmingCharacters(in: .whitespaces)) ?? -1
        return (start, total)
    }

    private static func openHandlingTruncation(at url: URL, resuming: Bool) throws -> FileHandle {
        if !resuming || !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        if resuming {
            try handle.seekToEnd()
        }
        return handle
    }
}

/// "Same scheme and host" — the rule behind every off-origin refusal in this file.
///
/// Deliberately not "same URL": `AppKitDownloadKit` has no `willPerformHTTPRedirection` policy
/// surface to hand a host, and `DownloadTransferResult` cannot report the URL a transfer actually
/// ended on, so the only safe choices are "follow a hop that cannot move the request's credentials
/// to someone else" or "refuse". Ports are ignored (same host, same credentials audience); scheme is
/// not (`https` → `http` would downgrade the transfer silently).
enum DownloadRedirectPolicy {
    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard
            let lhsScheme = lhs.scheme?.lowercased(),
            let rhsScheme = rhs.scheme?.lowercased(),
            let lhsHost = lhs.host?.lowercased(),
            let rhsHost = rhs.host?.lowercased()
        else {
            return false
        }
        return lhsScheme == rhsScheme && lhsHost == rhsHost
    }
}

/// Bridges `URLSessionDataDelegate` callbacks into an `AsyncThrowingStream` of events.
///
/// Every callback here runs on the session's delegate queue, hence the lock; the consumer is a
/// single task, so the stream itself never needs more than one reader.
///
/// It is also where the **off-origin guard** lives, for the same reason the response head is
/// validated here: this is the only place that sees the redirect before the system follows it. Two
/// checks, because URLSession offers two ways to end up somewhere else:
///
/// - `willPerformHTTPRedirection` — refuse the hop itself, so the request (and its headers) is never
///   sent to the new host;
/// - `didReceive response` — belt and braces, and the only thing that catches a response whose `url`
///   disagrees with the request for a reason other than a redirect.
private final class DownloadChunkReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Event {
        case response(URLResponse)
        case chunk(Data)
    }

    private let lock = NSLock()
    private let expectedURL: URL
    private var continuation: AsyncThrowingStream<Event, any Error>.Continuation?
    private var task: URLSessionDataTask?

    init(expectedURL: URL) {
        self.expectedURL = expectedURL
        super.init()
    }

    func makeStream() -> AsyncThrowingStream<Event, any Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            // A consumer that breaks out of `for try await` (bad status, cancellation) must stop
            // the transfer, not leave it running into a discarded file handle.
            continuation.onTermination = { [weak self] _ in self?.cancel() }
        }
    }

    func attach(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    /// Ends the stream with [error] and stops the transfer. Idempotent: whoever wins clears the
    /// continuation, so the `didCompleteWithError` that follows is a no-op.
    private func refuse(_ error: DownloadError) {
        lock.lock()
        let continuation = self.continuation
        let task = self.task
        self.continuation = nil
        self.task = nil
        lock.unlock()
        continuation?.finish(throwing: error)
        task?.cancel()
    }

    private func emit(_ event: Event) {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(event)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let responseURL = response.url
        if let responseURL, !DownloadRedirectPolicy.isSameOrigin(expectedURL, responseURL) {
            refuse(.crossOriginRedirect(from: expectedURL, to: responseURL))
            completionHandler(.cancel)
            return
        }
        emit(.response(response))
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let target = request.url
        guard let target, DownloadRedirectPolicy.isSameOrigin(expectedURL, target) else {
            // `nil` = do not follow. Cancelling as well stops the connection from delivering the
            // redirect body to a consumer that has already been handed an error.
            refuse(.crossOriginRedirect(from: expectedURL, to: target ?? expectedURL))
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        emit(.chunk(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        lock.unlock()
        if let error {
            continuation?.finish(throwing: DownloadError.network(error))
        } else {
            continuation?.finish()
        }
    }
}
