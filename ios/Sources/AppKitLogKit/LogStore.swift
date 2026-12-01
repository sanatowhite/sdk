import CryptoKit
import Foundation

/// One archive file as shown in a debug panel.
public struct LogFileInfo: Equatable, Sendable {
    public let name: String
    public let sizeBytes: Int
    public let fileSeq: Int

    public init(name: String, sizeBytes: Int, fileSeq: Int) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.fileSeq = fileSeq
    }
}

/// A snapshot, not a live stream — same choice Android's `:logkit` makes (`stats()` returns a
/// value the debug drawer refreshes manually, rather than a `Flow`).
public struct LogKitStats: Equatable, Sendable {
    public let files: [LogFileInfo]
    public let totalBytes: Int
    public let budgetBytes: Int
    public let queuedRecords: Int
    public let nextSequence: Int
    public let droppedRecords: Int
    public let evictedFiles: Int
    /// `false` once a write has failed (disk full, sandbox revoked). Callers should surface it.
    public let persistenceHealthy: Bool
    public let keyID: UInt32
    public let formatVersion: UInt8
}

/// Everything a write needs that must not be read from the ambient environment.
///
/// Production leaves every field at its default. Tests — and the golden-vector writer — replace
/// the clock, the randomness, the pid and the process/thread identity so a run produces
/// byte-identical files. Android has the same seams (injectable `Clock`, `SecureRandom`,
/// `providePid`, `resolveProcessTag`); without them "the committed fixture still matches what
/// this writer produces" would be a claim nobody could check.
struct LogWriterSeams {
    var random: LogRandom = .system
    var wallMillis: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// Monotonic anchor for `elapsedNanos` — the equivalent of Android's `System.nanoTime()`.
    var elapsedNanos: () -> Int64 = { Int64(bitPattern: DispatchTime.now().uptimeNanoseconds) }
    var threadID: () -> Int32
    var threadName: () -> String
    var pid: Int32
    var processTag: String

    /// The real environment: wall clock, monotonic clock, the calling thread, this process.
    static var production: LogWriterSeams {
        LogWriterSeams(
            random: .system,
            wallMillis: { Int64(Date().timeIntervalSince1970 * 1000) },
            elapsedNanos: { Int64(bitPattern: DispatchTime.now().uptimeNanoseconds) },
            threadID: { LogStore.currentThreadID() },
            threadName: { LogStore.currentThreadName() },
            pid: ProcessInfo.processInfo.processIdentifier,
            processTag: LogStore.defaultProcessTag()
        )
    }
}

/// File naming and directory scanning.
///
/// `logkit-<fileSeq:%012d>-<createdAtMillis:%013d>-<processTag>.logkit` — the Android writer's
/// exact scheme. Zero-padded sequence means lexical order == creation order, so a reader (or a
/// human running `ls`) sorts without parsing, and `fileSeq` is also inside the header so a
/// renamed file is still orderable.
enum LogDirectory {
    static let fileExtension = "logkit"
    static let prefix = "logkit-"
    static let maxProcessTagLength = 23

    static func fileName(sequence: Int, createdAtMillis: Int64, processTag: String) -> String {
        let seq = String(format: "%012d", sequence)
        let created = String(format: "%013lld", createdAtMillis)
        return "\(prefix)\(seq)-\(created)-\(sanitizeProcessTag(processTag)).\(fileExtension)"
    }

    /// `[A-Za-z0-9_]` only, ≤ 23 bytes — `-` and `.` are field separators in the name, so a tag
    /// containing them would make the name ambiguous. Same rule as Android's `ProcessTag`.
    static func sanitizeProcessTag(_ raw: String) -> String {
        let cleaned = raw.map { character -> Character in
            if character.isASCII, character.isLetter || character.isNumber || character == "_" {
                return character
            }
            return "_"
        }
        let trimmed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let capped = String(trimmed.prefix(maxProcessTagLength))
        return capped.isEmpty ? "ios" : capped
    }

    static func parse(_ name: String) -> (sequence: Int, createdAtMillis: Int64, processTag: String)? {
        guard name.hasPrefix(prefix), name.hasSuffix(".\(fileExtension)") else { return nil }
        let core = name.dropFirst(prefix.count).dropLast(fileExtension.count + 1)
        let parts = core.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, let sequence = Int(parts[0]) else { return nil }
        return (sequence, Int64(parts[1]) ?? 0, String(parts[2]))
    }

    static func existingFiles(in directory: URL) -> [(url: URL, sequence: Int, createdAtMillis: Int64, processTag: String, size: Int)] {
        let manager = FileManager.default
        let contents = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return contents.compactMap { url in
            guard let parsed = parse(url.lastPathComponent) else { return nil }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return (url, parsed.sequence, parsed.createdAtMillis, parsed.processTag, size)
        }
        .sorted { $0.sequence < $1.sequence }
    }
}

/// The single open archive file plus its encryption state.
final class ActiveLogFile {
    let url: URL
    let sequence: Int
    let contentKey: SymmetricKey
    let nonceSalt: Data
    private let handle: FileHandle
    private(set) var sizeBytes: Int
    private(set) var nextFrameIndex: UInt64 = 0

    init(
        url: URL,
        sequence: Int,
        contentKey: SymmetricKey,
        nonceSalt: Data,
        handle: FileHandle,
        sizeBytes: Int
    ) {
        self.url = url
        self.sequence = sequence
        self.contentKey = contentKey
        self.nonceSalt = nonceSalt
        self.handle = handle
        self.sizeBytes = sizeBytes
    }

    /// Appends one frame holding `records`, returning the bytes written.
    func append(_ records: [LogRecord], maxMessageBytes: Int) throws -> Int {
        var plaintext = Data()
        for record in records {
            plaintext.append(LogRecordCodec.encode(record, maxMessageBytes: maxMessageBytes))
        }
        let frame = try LogFrameCodec.seal(
            contentKey: contentKey,
            nonceSalt: nonceSalt,
            frameIndex: nextFrameIndex,
            firstRecordSeq: records.first?.seq ?? 0,
            recordCount: records.count,
            plaintext: plaintext,
            compress: true,
            // Android's writer never sets this bit in practice; keeping it clear makes the two
            // writers agree byte-for-byte on the golden fixture.
            flushInduced: false
        )
        try handle.write(contentsOf: frame)
        nextFrameIndex += 1
        sizeBytes += frame.count
        return frame.count
    }

    /// `fsync` — the only thing that makes "written" survive a crash, which is the entire reason
    /// a crash log exists.
    func synchronize() throws {
        try handle.synchronize()
    }

    func close() {
        try? handle.close()
    }
}

/// Owns the directory: header creation, rotation, oldest-first eviction, and the writer's
/// file handle.
///
/// All methods are called from `LogKit`'s single serial writer queue, so the type is intentionally
/// not thread-safe of its own — adding a second lock here would tempt callers to use it off-queue,
/// which is exactly how ordered logs stop being ordered.
final class LogStore {
    let directory: URL
    private let config: LogKitConfig
    private let recipientKey: P256.KeyAgreement.PublicKey
    private let seams: LogWriterSeams
    private var active: ActiveLogFile?
    private var nextSequence: Int
    private(set) var evictedFiles: Int = 0
    private(set) var lastWriteFailed = false

    private static let maxCreateAttempts = 8

    init(directory: URL, config: LogKitConfig, seams: LogWriterSeams = .production) throws {
        self.directory = directory
        self.config = config
        self.seams = seams
        guard let recipient = try? LogCrypto.recipientPublicKey(fromBase64: config.recipientPublicKeyBase64) else {
            throw LogFormatError.invalidRecipientKey
        }
        self.recipientKey = recipient
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = LogDirectory.existingFiles(in: directory)
        // Android's first file in an empty directory is fileSeq 0, not 1 — matching it keeps the
        // two writers agreeing on the whole file, name included.
        self.nextSequence = (existing.last?.sequence ?? -1) + 1
        evictIfNeeded(existing: existing)
    }

    var currentFileURL: URL? { active?.url }

    /// Writes `records` as one or more frames, rotating first when the next frame would push the
    /// file over its budget.
    ///
    /// The rotation decision is made from the **plaintext** size before anything is sealed:
    /// sealing with the old file's key and then writing into a new file would produce a frame
    /// nobody can ever decrypt (its nonce salt and content key belong to the previous file).
    func append(_ records: [LogRecord]) {
        guard !records.isEmpty else { return }
        do {
            for batch in frames(for: records) {
                let plaintextBytes = batch.reduce(0) { $0 + estimatedBytes($1) }
                if active != nil, estimatedFrameBytes(plaintextBytes) + (active?.sizeBytes ?? 0) > config.maxFileBytes {
                    closeActive()
                }
                let file = try ensureActiveFile()
                _ = try file.append(batch, maxMessageBytes: config.maxMessageBytes)
                if file.sizeBytes >= config.maxFileBytes {
                    // Rotate proactively so the *next* batch starts a fresh file instead of
                    // overshooting by one frame.
                    closeActive()
                }
            }
            evictIfNeeded(existing: nil)
            lastWriteFailed = false
        } catch {
            // A failed write must never propagate into the caller's business code — logging is a
            // side channel. It is recorded so `isHealthy` can tell the truth, and the file is
            // closed so the next append starts clean.
            lastWriteFailed = true
            closeActive()
        }
    }

    func flush() {
        do {
            try active?.synchronize()
        } catch {
            lastWriteFailed = true
        }
    }

    func stats(queuedRecords: Int, droppedRecords: Int) -> LogKitStats {
        flush()
        let existing = LogDirectory.existingFiles(in: directory)
        let infos = existing.map { file in
            LogFileInfo(
                name: file.url.lastPathComponent,
                sizeBytes: file.size,
                fileSeq: file.sequence
            )
        }
        return LogKitStats(
            files: infos,
            totalBytes: infos.reduce(0) { $0 + $1.sizeBytes },
            budgetBytes: config.totalBudgetBytes,
            queuedRecords: queuedRecords,
            nextSequence: nextSequence,
            droppedRecords: droppedRecords,
            evictedFiles: evictedFiles,
            persistenceHealthy: !lastWriteFailed,
            keyID: config.recipientKeyID,
            formatVersion: LogFormat.formatVersion
        )
    }

    /// Deletes every archive. Returns how many files were removed.
    @discardableResult
    func purge() -> Int {
        closeActive()
        let existing = LogDirectory.existingFiles(in: directory)
        var removed = 0
        for file in existing {
            if (try? FileManager.default.removeItem(at: file.url)) != nil { removed += 1 }
        }
        nextSequence = 0
        return removed
    }

    /// Closes the active file so it stops growing — the export path needs a sealed, complete file
    /// rather than one that is still being appended to.
    func closeCurrentFile() {
        closeActive()
    }

    // MARK: - Frame batching

    /// Splits `records` into runs that fit a frame.
    ///
    /// The cap is `maxFrameBytes`, additionally clamped so one frame cannot overshoot the *file*
    /// budget: a frame larger than `maxFileBytes` would make rotation impossible and produce a
    /// single oversized file (the failure mode `LogKitTests.testRotationAndOldestFirstEviction`
    /// guards).
    private func frames(for records: [LogRecord]) -> [[LogRecord]] {
        let cap = framePlaintextCap
        var batches: [[LogRecord]] = []
        var current: [LogRecord] = []
        var currentBytes = 0
        for record in records {
            let bytes = estimatedBytes(record)
            if !current.isEmpty, currentBytes + bytes > cap {
                batches.append(current)
                current = []
                currentBytes = 0
            }
            current.append(record)
            currentBytes += bytes
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    private var framePlaintextCap: Int {
        let overhead = LogFormat.frameHeaderLength + LogFormat.tagLength + 32
        let byFileBudget = max(1024, config.maxFileBytes - overhead)
        return max(1024, min(config.maxFrameBytes, byFileBudget))
    }

    /// Pessimistic upper bound (UTF-16 char counts rather than UTF-8 byte counts, so multi-byte
    /// characters only ever make it larger). It decides when to start a new frame; it never sizes
    /// an allocation.
    private func estimatedBytes(_ record: LogRecord) -> Int {
        LogRecordCodec.fixedLength + 4 + record.tag.count + record.threadName.count + record.message.count
    }

    /// Frame header + GCM tag + deflate's worst-case expansion on incompressible input.
    private func estimatedFrameBytes(_ plaintextBytes: Int) -> Int {
        plaintextBytes + LogFormat.frameHeaderLength + LogFormat.tagLength + 32
    }

    // MARK: - Internals

    private func ensureActiveFile() throws -> ActiveLogFile {
        if let active { return active }
        // `O_CREAT|O_EXCL` semantics, like Android's `LogDirectory.create`: if a file with the
        // computed name already exists (a leftover from an earlier run, another process, or a
        // clock that went backwards), move on to the next sequence instead of truncating it.
        // Appending into an existing file would reuse a content key and nonce salt — the one
        // mistake the format cannot survive.
        for _ in 0..<Self.maxCreateAttempts {
            let wallMillis = seams.wallMillis()
            let name = LogDirectory.fileName(
                sequence: nextSequence,
                createdAtMillis: wallMillis,
                processTag: seams.processTag
            )
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                nextSequence += 1
                continue
            }
            let created = try LogFileHeader.make(
                recipient: recipientKey,
                keyID: config.recipientKeyID,
                metadata: config.metadata,
                fileSeq: Int64(nextSequence),
                wallMillis: wallMillis,
                elapsedNanos: seams.elapsedNanos(),
                pid: seams.pid,
                processTag: seams.processTag,
                random: seams.random
            )
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                nextSequence += 1
                continue
            }
            let handle = try FileHandle(forWritingTo: url)
            let headerData = created.header.encoded()
            try handle.write(contentsOf: headerData)

            nextSequence += 1
            let file = ActiveLogFile(
                url: url,
                sequence: nextSequence - 1,
                contentKey: created.contentKey,
                nonceSalt: created.header.nonceSalt,
                handle: handle,
                sizeBytes: headerData.count
            )
            active = file
            return file
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private func closeActive() {
        active?.close()
        active = nil
    }

    /// Oldest first = smallest `fileSeq`, never `mtime` — a user changing the device date, an NTP
    /// correction, 1-second mtime granularity and `adb pull` rewriting mtimes all invert an
    /// mtime sort; `fileSeq` is the only stable order. The open file and each process tag's newest
    /// file are never evicted (another process may still be appending to its own newest file).
    private func evictIfNeeded(existing: [(url: URL, sequence: Int, createdAtMillis: Int64, processTag: String, size: Int)]?) {
        var files = existing ?? LogDirectory.existingFiles(in: directory)
        let activeName = active?.url.lastPathComponent

        func newestSequencePerTag() -> [String: Int] {
            var newest: [String: Int] = [:]
            for file in files {
                newest[file.processTag] = max(newest[file.processTag] ?? -1, file.sequence)
            }
            return newest
        }

        func evictOne() -> Bool {
            let newest = newestSequencePerTag()
            guard let victim = files.first(where: {
                $0.url.lastPathComponent != activeName && $0.sequence != newest[$0.processTag]
            }) else { return false }
            if (try? FileManager.default.removeItem(at: victim.url)) != nil { evictedFiles += 1 }
            files.removeAll { $0.url == victim.url }
            return true
        }

        while files.count > config.maxFileCount {
            if !evictOne() { break }
        }
        var total = files.reduce(0) { $0 + $1.size }
        while total > config.totalBudgetBytes {
            let before = files.count
            if !evictOne() { break }
            if files.count == before { break }
            total = files.reduce(0) { $0 + $1.size }
        }
    }

    // MARK: - Process identity

    static func currentThreadID() -> Int32 {
        Int32(bitPattern: pthread_mach_thread_np(pthread_self()))
    }

    static func currentThreadName() -> String {
        if Thread.isMainThread { return "main" }
        if let name = Thread.current.name, !name.isEmpty { return name }
        return "thread-\(currentThreadID())"
    }

    /// Android derives this from the process name so multi-process hosts share one directory
    /// without overwriting each other. iOS has no `android:process`, so the executable name is
    /// the closest stable equivalent.
    static func defaultProcessTag() -> String {
        LogDirectory.sanitizeProcessTag(ProcessInfo.processInfo.processName)
    }
}
