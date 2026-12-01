import Foundation

#if canImport(os)
import os
#endif

/// The rolling, encrypted, order-consistent log pipeline.
///
/// Behavioural contract (this text *is* the API — it mirrors Android `:logkit`'s contract
/// point for point, because a consumer switching platforms must not have to relearn it):
///
/// - `install` returns `false` if already installed, `true` otherwise. **It never throws and
///   never crashes** — a logging library that can take the app down is worse than no logging.
/// - Every `v/d/i/w/e` before `install` is a silent no-op (no allocation, no crash).
/// - `flushBlocking(timeout:)` returns `true` iff every record accepted **before** the call has
///   been written and `fsync`ed. It returns `false` on timeout or when persistence has failed.
///   Records enqueued concurrently *during* the call may or may not be included.
/// - `fatal(...)` writes at `.error` and immediately flushes; the return value is the flush's.
/// - There is **no `shutdown()`**: there is no correct moment to close a log pipeline in a
///   process that can be killed at any time, and a published API is additive-only, so a
///   wrongly-designed `shutdown()` would be permanent. Durability is `flushBlocking`'s job.
///
/// Threading: any thread may call any method. Records are ordered by the order in which they
/// were accepted by the queue (a single lock acquisition), and a single serial writer drains
/// that queue — so a record can never appear before one that was enqueued before it, and a
/// record is never interleaved with another.
public final class LogKit: @unchecked Sendable {
    public static let shared = LogKit()

    /// Default location: `<caches>/appkit-logkit`. Caches (not Documents) so the OS can reclaim
    /// archives under storage pressure — these are diagnostics, not user data.
    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("appkit-logkit", isDirectory: true)
    }

    private let stateLock = NSLock()
    private let writerQueue = DispatchQueue(label: "io.sanato.appkit.logkit.writer")

    private var store: LogStore?
    private var config: LogKitConfig = LogKitConfig()
    private var pending: [LogRecord] = []
    private var droppedRecords: Int = 0
    private var isDraining = false
    private var installed = false

    #if canImport(os)
    private var osLogger: Logger?
    #endif

    public init() {}

    // MARK: - Lifecycle

    /// Installs the pipeline. Idempotent and non-throwing.
    ///
    /// - Returns: `true` on first install, `false` if already installed or if the directory
    ///   could not be prepared (in which case the pipeline stays uninstalled and every call
    ///   stays a no-op — a broken log directory must not break the app).
    @discardableResult
    public func install(
        directory: URL = LogKit.defaultDirectory,
        config: LogKitConfig = LogKitConfig()
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !installed else { return false }
        do {
            let store = try LogStore(directory: directory, config: config)
            self.store = store
            self.config = config
            self.installed = true
            #if canImport(os)
            if config.mirrorToOSLog {
                osLogger = Logger(subsystem: "io.sanato.appkit.logkit", category: "log")
            }
            #endif
            return true
        } catch {
            return false
        }
    }

    public var isInstalled: Bool { installedSnapshot }

    private var installedSnapshot: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return installed
    }

    /// `false` once a write has failed since the last successful one.
    public var isHealthy: Bool {
        stateLock.lock()
        let store = self.store
        stateLock.unlock()
        return store?.lastWriteFailed == false
    }

    // MARK: - Writing

    public func verbose(_ message: String, tag: String = "app") { log(.verbose, tag: tag, message: message) }
    public func debug(_ message: String, tag: String = "app") { log(.debug, tag: tag, message: message) }
    public func info(_ message: String, tag: String = "app") { log(.info, tag: tag, message: message) }
    public func warning(_ message: String, tag: String = "app") { log(.warning, tag: tag, message: message) }
    public func error(_ message: String, tag: String = "app") { log(.error, tag: tag, message: message) }

    public func log(_ level: LogLevel, tag: String, message: String) {
        stateLock.lock()
        guard installed, level >= config.minLevel else {
            stateLock.unlock()
            return
        }
        let truncated = Self.truncate(message, limit: config.maxMessageBytes)
        let record = LogRecord(
            level: level,
            tag: tag,
            message: truncated,
            timestampMillis: Int64(Date().timeIntervalSince1970 * 1000)
        )
        if pending.count >= config.queueCapacity {
            // Drop the **oldest** — the newest lines are the crash context that matters.
            pending.removeFirst()
            droppedRecords += 1
        }
        pending.append(record)
        let shouldSchedule = !isDraining
        isDraining = true
        stateLock.unlock()

        #if canImport(os)
        if let osLogger {
            osLogger.log(level: .default, "\(tag, privacy: .public) \(truncated, privacy: .public)")
        }
        #endif

        if shouldSchedule {
            writerQueue.async { [weak self] in self?.drainSynchronously() }
        }
    }

    /// Writes at `.error` and flushes immediately. The crash-handler entry point.
    @discardableResult
    public func fatal(tag: String, message: String, error: (any Error)? = nil) -> Bool {
        let rendered = error.map { "\(message) | \(String(describing: $0))" } ?? message
        log(.error, tag: tag, message: rendered)
        return flushBlocking(timeout: 0.5)
    }

    // MARK: - Durability

    /// Blocks the calling thread until the queue is drained and the file is `fsync`ed.
    ///
    /// ⚠️ Never call this on the main thread of a UI app outside a crash/critical path — the
    /// whole design of the pipeline is "callers never block". This exists for exactly the cases
    /// where blocking is the point (about to crash, about to leave the process).
    @discardableResult
    public func flushBlocking(timeout: TimeInterval) -> Bool {
        guard installedSnapshot else { return true } // vacuously true, matching Android

        let semaphore = DispatchSemaphore(value: 0)
        writerQueue.async { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            self.drainSynchronously()
            self.store?.flush()
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + timeout) == .success
    }

    /// Async variant of `flushBlocking` for ordinary call sites.
    @discardableResult
    public func flush() async -> Bool {
        guard installedSnapshot else { return true }

        return await withCheckedContinuation { continuation in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }
                self.drainSynchronously()
                self.store?.flush()
                continuation.resume(returning: self.store?.lastWriteFailed == false)
            }
        }
    }

    // MARK: - Introspection

    public func stats() -> LogKitStats {
        stateLock.lock()
        let store = self.store
        let queued = pending.count
        let dropped = droppedRecords
        stateLock.unlock()

        guard let store else {
            return LogKitStats(
                files: [],
                totalBytes: 0,
                budgetBytes: 0,
                queuedRecords: queued,
                nextSequence: 0,
                droppedRecords: dropped,
                evictedFiles: 0,
                persistenceHealthy: false,
                keyID: 0,
                formatVersion: LogFormat.formatVersion
            )
        }
        return writerQueue.sync { store.stats(queuedRecords: queued, droppedRecords: dropped) }
    }

    public func droppedRecordCount() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return droppedRecords
    }

    /// Deletes every archive. Returns how many files were removed.
    @discardableResult
    public func purge() -> Int {
        stateLock.lock()
        let store = self.store
        pending.removeAll()
        stateLock.unlock()
        guard let store else { return 0 }
        return writerQueue.sync { store.purge() }
    }

    /// Where the archives live — hand these to a share sheet. Bundling them into one zip (what
    /// Android's `export(destination:)` does) is not implemented yet.
    public func archiveURLs() -> [URL] {
        stateLock.lock()
        let directory = store?.directory
        stateLock.unlock()
        guard let directory else { return [] }
        return LogDirectory.existingFiles(in: directory).map(\.url)
    }

    // MARK: - Internals

    /// Must only ever run on `writerQueue`.
    private func drainSynchronously() {
        while true {
            stateLock.lock()
            guard !pending.isEmpty else {
                isDraining = false
                stateLock.unlock()
                return
            }
            let batch = pending
            pending.removeAll()
            let store = self.store
            stateLock.unlock()
            store?.append(batch)
        }
    }

    /// Truncates by **bytes** (the on-disk budget), backing off to a UTF-8 scalar boundary so a
    /// multi-byte character is never cut in half.
    static func truncate(_ message: String, limit: Int) -> String {
        let allBytes = Array(message.utf8)
        guard allBytes.count > limit else { return message }
        let marker = "…[truncated]"
        var cut = max(0, limit - marker.utf8.count)
        while cut > 0, cut < allBytes.count, (allBytes[cut] & 0b1100_0000) == 0b1000_0000 {
            cut -= 1
        }
        return String(decoding: allBytes[0..<cut], as: UTF8.self) + marker
    }
}
