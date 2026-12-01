import CryptoKit
import Foundation

public struct DownloadRequest: Equatable, Sendable {
    public var url: URL
    public var fileName: String
    /// `nil` → use `DownloadConfig.downloadDirectory`.
    public var destinationDirectory: URL?
    /// Optional integrity check, verified after the transfer completes.
    public var sha256: String?
    public var headers: [String: String]
    public var allowsMeteredNetwork: Bool
    /// Higher runs first; ties broken by enqueue order.
    public var priority: Int

    public init(
        url: URL,
        fileName: String,
        destinationDirectory: URL? = nil,
        sha256: String? = nil,
        headers: [String: String] = [:],
        allowsMeteredNetwork: Bool = true,
        priority: Int = 0
    ) {
        self.url = url
        self.fileName = fileName
        self.destinationDirectory = destinationDirectory
        self.sha256 = sha256
        self.headers = headers
        self.allowsMeteredNetwork = allowsMeteredNetwork
        self.priority = priority
    }

    /// Stable identity derived from `url` + `fileName` — **not** a random id.
    ///
    /// Calling `enqueue` again with an equivalent request (e.g. after a process restart) must
    /// resume the same on-disk task instead of starting a duplicate. That is only possible if
    /// the id is a pure function of the request.
    public var taskID: String {
        Self.taskID(url: url, fileName: fileName)
    }

    public static func taskID(url: URL, fileName: String) -> String {
        let digest = SHA256.hash(data: Data("\(url.absoluteString)|\(fileName)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

public struct DownloadConfig {
    public var downloadDirectory: URL
    /// Hard cap on transfers running **at the same time**.
    ///
    /// This is enforced by `Downloader`'s queue: extra tasks sit in `DownloadState.queued` until a
    /// slot frees up, in `DownloadRequest.priority` order and FIFO within a band. (It used to be a
    /// stored-but-unread field — every `run(id:)` transferred immediately, so the cap had no
    /// effect. Same value, real behaviour now.)
    public var maxConcurrent: Int
    public var retryPolicy: DownloadRetryPolicy
    /// Whether transfers may run on a cellular connection.
    public var allowsCellular: Bool

    public init(
        downloadDirectory: URL,
        maxConcurrent: Int = 2,
        retryPolicy: DownloadRetryPolicy = DownloadRetryPolicy(),
        allowsCellular: Bool = true
    ) {
        self.downloadDirectory = downloadDirectory
        self.maxConcurrent = max(1, maxConcurrent)
        self.retryPolicy = retryPolicy
        self.allowsCellular = allowsCellular
    }

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("appkit-downloads", isDirectory: true)
    }
}

/// Retry budget for one task. A retrying transfer **keeps its concurrency slot** while it backs
/// off (it stays `running`), so a retry can never open a second transfer, jump the queue, or be
/// starved by it — it is bounded by `maxAttempts` and gives the slot back as soon as they run out.
public struct DownloadRetryPolicy: Equatable, Sendable {
    public var maxAttempts: Int
    public var baseDelaySeconds: Double

    public init(maxAttempts: Int = 3, baseDelaySeconds: Double = 0.5) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelaySeconds = baseDelaySeconds
    }

    public func delaySeconds(attempt: Int) -> Double {
        baseDelaySeconds * pow(2, Double(max(0, attempt - 1)))
    }
}

public enum DownloadError: Error, LocalizedError {
    case http(code: Int)
    case network(any Error)
    case io(any Error)
    /// The server answered a resumed request in a way that means "you have to start over" —
    /// a `200` where a `206` was required, or a `Content-Range` whose start disagrees with the
    /// requested `Range`.
    case unexpectedResponse(httpCode: Int, detail: String)
    case checksumMismatch(expected: String, actual: String)
    case cancelled
    case maxAttemptsExceeded(attempts: Int, underlying: (any Error)?)

    public var errorDescription: String? {
        switch self {
        case let .http(code): return "HTTP \(code)"
        case let .network(error): return "Network error: \(error.localizedDescription)"
        case let .io(error): return "Disk error: \(error.localizedDescription)"
        case let .unexpectedResponse(code, detail):
            return "Unexpected response for resume: HTTP \(code) (\(detail))"
        case let .checksumMismatch(expected, actual):
            return "Checksum mismatch: expected \(expected), got \(actual)"
        case .cancelled: return "Cancelled."
        case let .maxAttemptsExceeded(attempts, _): return "Gave up after \(attempts) attempts."
        }
    }
}

/// `sealed`-style state — `failed` must carry *why*, `running`/`paused` must carry *how far*,
/// so an enum rather than a flag set (same reasoning as the Android type).
public enum DownloadState {
    /// Registered and submitted, **waiting for a concurrency slot** — no transfer is in flight and
    /// no request has been made. This is `DownloadConfig.maxConcurrent` in observable form: with a
    /// cap of 2 and five submitted tasks, three of them are `.queued`.
    ///
    /// (Android's `DownloadState.Queued` carries exactly the same meaning: "persisted, not yet
    /// handed to the engine".)
    case queued
    case running(bytesDownloaded: Int64, totalBytes: Int64)
    case paused(bytesDownloaded: Int64, totalBytes: Int64)
    case completed(fileURL: URL, totalBytes: Int64)
    case failed(error: DownloadError, bytesDownloaded: Int64, totalBytes: Int64)
    /// Terminal and cleaned up — nothing to resume, unlike `.paused`/`.failed`.
    case canceled

    public var progress: Double? {
        switch self {
        case let .running(done, total), let .paused(done, total), let .failed(_, done, total):
            guard total > 0 else { return nil }
            return min(1, Double(done) / Double(total))
        case let .completed(_, total):
            return total > 0 ? 1 : nil
        case .queued, .canceled:
            return nil
        }
    }
}

public struct DownloadTask {
    public let id: String
    public let request: DownloadRequest
    public var state: DownloadState

    public init(id: String, request: DownloadRequest, state: DownloadState) {
        self.id = id
        self.request = request
        self.state = state
    }
}

/// One row of the queue-level summary the notifier renders.
///
/// `queuedCount` is iOS-specific: Android folds waiting tasks into `activeCount` (`Running` ∪
/// `Queued`). Keeping them separate is what lets a host say "2 downloading, 3 waiting" instead of
/// "5 in progress", and lets the notifier's progress bar ignore tasks that have not started.
/// `activeCount` here still means **transferring right now**.
public struct DownloadSummary: Equatable, Sendable {
    public let activeCount: Int
    public let queuedCount: Int
    public let totalCount: Int
    /// `-1` while at least one active task's total size is unknown.
    public let overallPercent: Int
    public let canPause: Bool
    public let canResume: Bool

    public init(
        activeCount: Int,
        totalCount: Int,
        overallPercent: Int,
        canPause: Bool,
        canResume: Bool,
        queuedCount: Int = 0
    ) {
        self.activeCount = activeCount
        self.queuedCount = queuedCount
        self.totalCount = totalCount
        self.overallPercent = overallPercent
        self.canPause = canPause
        self.canResume = canResume
    }

    /// Derives the summary from a task list — pure, so it is testable.
    public static func make(from tasks: [DownloadTask]) -> DownloadSummary {
        let active = tasks.filter {
            if case .running = $0.state { return true }
            return false
        }
        let queued = tasks.filter {
            if case .queued = $0.state { return true }
            return false
        }
        let resumable = tasks.contains {
            if case .paused = $0.state { return true }
            return false
        }
        let known = tasks.compactMap(\.state.progress)
        let percent = known.isEmpty ? -1 : Int((known.reduce(0, +) / Double(known.count) * 100).rounded())
        return DownloadSummary(
            activeCount: active.count,
            totalCount: tasks.count,
            overallPercent: percent,
            canPause: !active.isEmpty,
            canResume: resumable,
            queuedCount: queued.count
        )
    }
}

/// SHA-256 over a file, streamed so a multi-GB download isn't loaded into memory.
public enum FileChecksum {
    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
