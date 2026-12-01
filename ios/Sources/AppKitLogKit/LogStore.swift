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

/// File naming and directory scanning.
enum LogDirectory {
    static let fileExtension = "logkit"
    static let prefix = "logkit-"

    /// `logkit-<seq:012d>-<createdAtMillis:013d>-ios.logkit`
    ///
    /// Zero-padded sequence means lexical order == creation order, so a reader (or a human
    /// running `ls`) can sort without parsing. Same property the Android writer gives itself.
    static func fileName(sequence: Int, createdAtMillis: Int64) -> String {
        let seq = String(format: "%012d", sequence)
        let created = String(format: "%013lld", createdAtMillis)
        return "\(prefix)\(seq)-\(created)-ios.\(fileExtension)"
    }

    static func parse(_ name: String) -> (sequence: Int, createdAtMillis: Int64)? {
        guard name.hasPrefix(prefix), name.hasSuffix(".\(fileExtension)") else { return nil }
        let core = name.dropFirst(prefix.count).dropLast(fileExtension.count + 1)
        let parts = core.split(separator: "-")
        guard parts.count >= 2, let sequence = Int(parts[0]) else { return nil }
        return (sequence, Int64(parts[1]) ?? 0)
    }

    static func existingFiles(in directory: URL) -> [(url: URL, sequence: Int, size: Int)] {
        let manager = FileManager.default
        let contents = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return contents.compactMap { url in
            guard let parsed = parse(url.lastPathComponent) else { return nil }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return (url, parsed.sequence, size)
        }
        .sorted { $0.sequence < $1.sequence }
    }
}

/// The single open archive file plus its encryption state.
final class ActiveLogFile {
    let url: URL
    let sequence: Int
    let contentKey: SymmetricKey
    let noncePrefix: Data
    private let handle: FileHandle
    private(set) var sizeBytes: Int
    private var frameCounter: UInt64 = 0
    private let keyID: UInt32

    init(
        url: URL,
        sequence: Int,
        contentKey: SymmetricKey,
        noncePrefix: Data,
        handle: FileHandle,
        sizeBytes: Int,
        keyID: UInt32
    ) {
        self.url = url
        self.sequence = sequence
        self.contentKey = contentKey
        self.noncePrefix = noncePrefix
        self.handle = handle
        self.sizeBytes = sizeBytes
        self.keyID = keyID
    }

    /// Appends one record as a sealed frame. Returns the bytes written.
    func append(_ record: LogRecord) throws -> Int {
        let plaintext = LogRecordCodec.encode(record)
        var flags: UInt8 = 0
        var payload = plaintext
        if let compressed = try? LogCompression.compress(plaintext), compressed.count < plaintext.count {
            payload = compressed
            flags |= LogFormat.flagCompressed
        }

        let nonce = LogCrypto.nonce(prefix: noncePrefix, counter: frameCounter)
        frameCounter += 1
        let sealed = try LogCrypto.seal(payload, using: contentKey, nonce: nonce)

        var frame = ByteWriter()
        frame.u32(UInt32(sealed.count + 1))
        frame.u8(flags)
        frame.bytes(sealed)
        try handle.write(contentsOf: frame.data)
        sizeBytes += frame.data.count
        return frame.data.count
    }

    /// `fsync` — the only thing that makes "written" survive a crash, which is the entire
    /// reason a crash log exists.
    func synchronize() throws {
        try handle.synchronize()
    }

    func close() {
        try? handle.close()
    }
}

/// Owns the directory: rotation, oldest-first eviction, and the writer's file handle.
///
/// All methods are called from `LogKit`'s single serial writer queue, so the type is
/// intentionally not thread-safe of its own — adding a second lock here would tempt callers to
/// use it off-queue, which is exactly how ordered logs stop being ordered.
final class LogStore {
    let directory: URL
    private let config: LogKitConfig
    private let recipientKey: P256.KeyAgreement.PublicKey
    private var active: ActiveLogFile?
    private var nextSequence: Int
    private(set) var evictedFiles: Int = 0
    private(set) var lastWriteFailed = false

    init(directory: URL, config: LogKitConfig) throws {
        self.directory = directory
        self.config = config
        guard let recipient = try? LogCrypto.recipientPublicKey(fromBase64: config.recipientPublicKeyBase64) else {
            throw LogFormatError.invalidRecipientKey
        }
        self.recipientKey = recipient
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = LogDirectory.existingFiles(in: directory)
        self.nextSequence = (existing.last?.sequence ?? 0) + 1
        evictIfNeeded(existing: existing)
    }

    var currentFileURL: URL? { active?.url }

    func append(_ records: [LogRecord]) {
        guard !records.isEmpty else { return }
        do {
            for record in records {
                let file = try ensureActiveFile()
                let frameSize = try file.append(record)
                if file.sizeBytes >= config.maxFileBytes, frameSize < config.maxFileBytes {
                    // Rotate proactively once the file is at budget, so the *next* record
                    // starts a fresh file instead of overshooting by one frame.
                    closeActive()
                }
            }
            evictIfNeeded(existing: nil)
            lastWriteFailed = false
        } catch {
            // A failed write must never propagate into the caller's business code — logging is
            // a side channel. It is recorded so `isHealthy()` can tell the truth.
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
        nextSequence = 1
        return removed
    }

    // MARK: - Internals

    private func ensureActiveFile() throws -> ActiveLogFile {
        if let active { return active }
        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
        let name = LogDirectory.fileName(sequence: nextSequence, createdAtMillis: nowMillis)
        let url = directory.appendingPathComponent(name)

        let created = try LogFileHeader.make(
            recipient: recipientKey,
            keyID: config.recipientKeyID,
            metadata: config.metadata
        )
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        let headerData = created.header.encoded()
        try handle.write(contentsOf: headerData)

        nextSequence += 1
        let file = ActiveLogFile(
            url: url,
            sequence: nextSequence - 1,
            contentKey: created.contentKey,
            noncePrefix: created.header.wrapNonce,
            handle: handle,
            sizeBytes: headerData.count,
            keyID: config.recipientKeyID
        )
        active = file
        return file
    }

    private func closeActive() {
        active?.close()
        active = nil
    }

    /// Oldest-first: the sequence is zero-padded, so lexical order is creation order.
    private func evictIfNeeded(existing: [(url: URL, sequence: Int, size: Int)]?) {
        var files = existing ?? LogDirectory.existingFiles(in: directory)
        let activeName = active?.url.lastPathComponent

        while files.count > config.maxFileCount {
            guard let victim = files.first(where: { $0.url.lastPathComponent != activeName }) else { break }
            if (try? FileManager.default.removeItem(at: victim.url)) != nil { evictedFiles += 1 }
            files.removeAll { $0.url == victim.url }
        }

        var total = files.reduce(0) { $0 + $1.size }
        while total > config.totalBudgetBytes, files.count > 1 {
            guard let victim = files.first(where: { $0.url.lastPathComponent != activeName }) else { break }
            if (try? FileManager.default.removeItem(at: victim.url)) != nil { evictedFiles += 1 }
            total -= victim.size
            files.removeAll { $0.url == victim.url }
        }
    }
}
