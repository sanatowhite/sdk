import Foundation

#if canImport(os)
import os
#endif

/// The rolling, encrypted, order-consistent log pipeline.
///
/// Behavioural contract (this text *is* the API — it mirrors Android `:logkit`'s contract point
/// for point, because a consumer switching platforms must not have to relearn it):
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
/// The on-disk format is `LKF1`, byte-compatible with Android `:logkit` — a file written on
/// either platform decrypts on the other. See `LogFormat` and the golden-vector tests.
///
/// Threading: any thread may call any method. Records are ordered by the order in which they
/// were accepted by the queue (a single lock acquisition) and carry a strictly increasing `seq`,
/// which is the format's real total order; a single serial writer drains that queue — so a record
/// can never appear before one that was enqueued before it, and a record is never interleaved
/// with another.
///
/// ## Why `@unchecked Sendable` and not plain `Sendable`
///
/// The class holds mutable state, so `Sendable` is a *claim*; this is the list you can check it
/// against. Every stored property falls into exactly one of these buckets:
///
/// - **Guarded by `stateLock`** (`NSLock`): `store`, `config`, `pending`, `droppedRecords`,
///   `isDraining`, `installed`, `nextSequence`, `osLogger`. Every read and every write of these
///   happens between `stateLock.lock()`/`unlock()` — including the `osLogger` read in `log(_:tag:message:)`,
///   which is captured inside the same critical section that decides whether the record is accepted,
///   so a concurrent `install()` can never be observed half-published.
/// - **Only ever touched on `writerQueue`**: `isDrainInProgress`. No other thread reads it; the only
///   entry points that mutate it (`drainSynchronously`) are either invoked as a block *on* that queue
///   or reached through `writerQueue.sync` — see `isOnWriterQueue`, which exists precisely so the
///   queue's own thread cannot `sync` onto itself.
/// - **Immutable after `init`** (`let`): `writerQueue`, `seams`, and the statics. `seams`' closures are
///   called from the `stateLock` section *and* from the writer queue (`LogStore` keeps its own copy),
///   which is the seam's contract: they must be pure functions of the environment. The production
///   seams are; the test-only determinism seam is the single exception and is not used in production.
///
/// Nothing else is shared: `LogStore` is confined to `writerQueue` by the same rule (see its own doc
/// comment), and `LogRecord`/`LogKitStats`/`LogFileInfo` are value types.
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
    private let seams: LogWriterSeams

    /// Marks `writerQueue` so a call made *from* it can recognise itself. `stats()`/`flushBlocking()`
    /// need that: `sync`ing onto the queue you are already running on deadlocks, and queueing a block
    /// behind yourself burns the whole timeout and reports a durability failure that never happened.
    /// Android's `LogKitCore.flushBlocking` has the same writer-thread branch (`drainAndFlushInline`).
    private static let writerQueueKey = DispatchSpecificKey<UInt8>()

    private var store: LogStore?
    private var config: LogKitConfig = LogKitConfig()
    private var pending: [LogRecord] = []
    private var droppedRecords: Int = 0
    private var isDraining = false
    /// Only ever touched on `writerQueue`. A re-entrant drain (a caller inside the queue) must not
    /// start a second one: `LogStore.append` is not re-entrant — an inner call would open a second
    /// file while the outer one has not assigned `active` yet.
    private var isDrainInProgress = false
    private var installed = false
    /// The record sequence — the format's only total order. Assigned under `stateLock` together
    /// with the queue append, so `seq` order == acceptance order even under concurrency.
    private var nextSequence: Int64 = 0

    #if canImport(os)
    private var osLogger: Logger?
    #endif

    /// `true` when this package was compiled with `DEBUG`, i.e. when mirroring a line to
    /// `os.Logger` is allowed at all.
    ///
    /// Compile-time on purpose. `AppKitLogKit` is a Tier-0 module with **zero** internal
    /// dependencies, so it cannot reach `AppKitCommon`'s runtime `BuildEnvironment`; and a
    /// runtime check alone would still be the wrong shape here — the question is not "is the
    /// app debuggable right now" but "does this binary contain the call that writes user text
    /// into the system log at all". A release build must be *structurally* incapable of it, so
    /// the branch is compiled out rather than taken at runtime.
    static let osLogMirroringCompiledIn: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    /// The whole rule, isolated so it is testable in any configuration:
    /// `mirrorToOSLog` is a **request**, and a release compilation denies it.
    static func shouldMirrorToOSLog(requested: Bool, compiledInDebug: Bool) -> Bool {
        requested && compiledInDebug
    }

    public init() {
        self.seams = .production
        writerQueue.setSpecific(key: Self.writerQueueKey, value: 1)
    }

    /// Determinism seam for tests and the golden-vector writer. Internal on purpose: a published
    /// initializer taking a clock and a RNG would freeze that shape into the API forever.
    internal init(seams: LogWriterSeams) {
        self.seams = seams
        writerQueue.setSpecific(key: Self.writerQueueKey, value: 1)
    }

    /// `true` when the caller is running on `writerQueue` itself.
    private var isOnWriterQueue: Bool {
        DispatchQueue.getSpecific(key: Self.writerQueueKey) != nil
    }

    private var storeSnapshot: LogStore? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return store
    }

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
            let store = try LogStore(directory: directory, config: config, seams: seams)
            self.store = store
            self.config = config
            self.installed = true
            #if canImport(os)
            if Self.shouldMirrorToOSLog(
                requested: config.mirrorToOSLog,
                compiledInDebug: Self.osLogMirroringCompiledIn
            ) {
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
            seq: nextSequence,
            level: level,
            tag: tag,
            message: truncated,
            threadID: seams.threadID(),
            threadName: seams.threadName(),
            timestampMillis: seams.wallMillis(),
            elapsedNanos: seams.elapsedNanos()
        )
        nextSequence += 1
        if pending.count >= config.queueCapacity {
            // Drop the **oldest** — the newest lines are the crash context that matters.
            pending.removeFirst()
            droppedRecords += 1
        }
        pending.append(record)
        let shouldSchedule = !isDraining
        isDraining = true
        // Read under the lock: `install()` writes it under the same lock, so taking a snapshot here is
        // what keeps the `@unchecked Sendable` claim on this class true. (`Logger` is `Sendable`, so the
        // snapshot may outlive the critical section.)
        #if canImport(os)
        let mirrorLogger = osLogger
        #endif
        stateLock.unlock()

        #if canImport(os)
        if let mirrorLogger {
            mirrorLogger.log(level: .default, "\(tag, privacy: .public) \(truncated, privacy: .public)")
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

        if isOnWriterQueue {
            // Already inside the queue: draining inline is the only correct answer. Going through the
            // queue would either deadlock (`sync`) or time out and report "not durable" to a caller
            // that is, at that moment, the only writer alive.
            drainSynchronously()
            storeSnapshot?.flush()
            return storeSnapshot?.lastWriteFailed == false
        }

        let semaphore = DispatchSemaphore(value: 0)
        writerQueue.async { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            self.drainSynchronously()
            self.storeSnapshot?.flush()
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return false }
        // Drained and fsynced — but a write that failed since the last successful one means some of
        // those records never made it, so reporting `true` here would be a lie about durability.
        return storeSnapshot?.lastWriteFailed == false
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
                self.storeSnapshot?.flush()
                continuation.resume(returning: self.storeSnapshot?.lastWriteFailed == false)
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
        // `store.stats` touches the file handle, so it belongs on the writer queue — unless we already
        // are the writer queue, where `sync` would deadlock and freeze every later record with it.
        if isOnWriterQueue {
            return store.stats(queuedRecords: queued, droppedRecords: dropped)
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

    /// Where the archives live — hand these to a share sheet.
    public func archiveURLs() -> [URL] {
        stateLock.lock()
        let directory = store?.directory
        stateLock.unlock()
        guard let directory else { return [] }
        return LogDirectory.existingFiles(in: directory).map(\.url)
    }

    /// Packs every archive into a zip at `destination` (Android's `export(destination:)`).
    ///
    /// The active file is closed first, so the archive never contains a file that is still being
    /// appended to — the same reason Android queues a `RotateBarrier` before exporting.
    ///
    /// ⚠️ Does IO proportional to the log budget (up to ~5 MB). Do not call it on the main thread.
    /// The zip does **not** count against the log budget: peak is roughly twice the budget.
    @discardableResult
    public func export(to destination: URL) -> Bool {
        stateLock.lock()
        let store = self.store
        stateLock.unlock()
        guard let store else { return false }
        return writerQueue.sync {
            drainSynchronously()
            store.flush()
            store.closeCurrentFile()
            return LogExportArchive.export(directory: store.directory, destination: destination)
        }
    }

    // MARK: - Internals

    /// Must only ever run on `writerQueue`. Re-entrant calls (a caller that reached the queue and
    /// called back into the kit) return immediately: `LogStore.append` is not re-entrant.
    private func drainSynchronously() {
        if isDrainInProgress { return }
        isDrainInProgress = true
        defer { isDrainInProgress = false }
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
