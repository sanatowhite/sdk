import CryptoKit
import XCTest
@testable import AppKitLogKit

/// Shared scaffolding for the LogKit suites that guard against **silent data loss**.
///
/// Four things every one of them needs: a private temp directory, a throwaway recipient keypair (the
/// built-in template key's private half is deliberately absent from the repository, so a
/// default-configured archive cannot be read back — that is the point), writer seams that make the
/// clock/randomness deterministic, and a zip reader that does not shell out to `unzip`. Keeping them
/// here is what lets each test read as the single invariant it pins.
class LogKitTestCase: XCTestCase {
    var directory: URL!
    var generated: LogKeyPair.Generated!
    var config: LogKitConfig!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-logkit-\(UUID().uuidString)", isDirectory: true)
        generated = LogKeyPair.generate()
        config = LogKitConfig(
            recipientPublicKeyBase64: generated.publicKeyBase64SPKI,
            recipientKeyID: generated.keyID
        )
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    // MARK: - Config and seams

    /// `LogKitConfig.init` clamps its arguments; mutating a copy afterwards does not, which is what
    /// lets a test ask for a 2 KiB budget without re-deriving every other default.
    func makeConfig(_ mutate: (inout LogKitConfig) -> Void = { _ in }) -> LogKitConfig {
        var value = config!
        mutate(&value)
        return value
    }

    /// A fixed LCG, so two runs write the same bytes and a corruption test can splice at an offset
    /// it computed instead of one it guessed.
    /// `@unchecked Sendable` **and** a real lock, not just the annotation: `LogRandom.source` is a
    /// `@Sendable` closure handed to the writer, and the writer is allowed to call it from more
    /// than one thread (that is the point of `:logkit`). The lock is what makes the shared LCG
    /// safe; the conformance alone would only be a promise.
    final class FixedRandom: @unchecked Sendable {
        private let lock = NSLock()
        private var state: UInt64 = 0x9E37_79B9_7F4A_7C15

        private func nextByte() -> UInt8 {
            lock.lock()
            defer { lock.unlock() }
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 33)
        }

        var source: LogRandom {
            LogRandom { [self] count in
                Data((0..<max(0, count)).map { _ in nextByte() })
            }
        }
    }

    /// Every nondeterministic input a write reads, pinned. `processTag` stays `[A-Za-z0-9_]` and
    /// short, matching `LogDirectory.sanitizeProcessTag`'s contract.
    func makeSeams(
        wallMillis: @escaping () -> Int64 = { 1_700_000_000_000 },
        elapsedNanos: @escaping () -> Int64 = { 1_000_000_000 },
        threadID: @escaping () -> Int32 = { 1 },
        threadName: @escaping () -> String = { "main" },
        pid: Int32 = 4242,
        processTag: String = "logtest"
    ) -> LogWriterSeams {
        LogWriterSeams(
            random: FixedRandom().source,
            wallMillis: wallMillis,
            elapsedNanos: elapsedNanos,
            threadID: threadID,
            threadName: threadName,
            pid: pid,
            processTag: processTag
        )
    }

    // MARK: - Reading back what was written

    /// Deterministic, **incompressible** text. Rotation and budget eviction look at real bytes on disk,
    /// while sealing deflates each frame — a message made of one repeated character compresses to
    /// nothing and would let a "the directory stays inside its budget" test pass without ever evicting.
    func incompressibleMessage(_ index: Int, bytes: Int = 200) -> String {
        let random = FixedRandom()
        let raw = random.source.bytes(bytes)
        let hex = raw.map { String(format: "%02x", $0) }.joined()
        return "\(index)-\(hex)"
    }

    /// Every record of every archive, in *file name* order. Sorting by name rather than by sequence
    /// is deliberate: the zero-padded name is what a support engineer's `ls` sees, so "name order ==
    /// write order" is the property under test, not an implementation detail.
    func readAll(_ kit: LogKit) throws -> [LogRecord] {
        var records: [LogRecord] = []
        for url in kit.archiveURLs().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            records.append(contentsOf: try LogArchiveReader.readDetailed(
                url: url,
                privateKey: generated.privateKey
            ).records)
        }
        return records
    }

    func record(
        _ seq: Int64,
        level: LogLevel = .debug,
        tag: String = "t",
        message: String? = nil,
        threadID: Int32 = 1,
        threadName: String = "main",
        timestampMillis: Int64? = nil,
        elapsedNanos: Int64? = nil
    ) -> LogRecord {
        LogRecord(
            seq: seq,
            level: level,
            tag: tag,
            message: message ?? "message-\(seq)",
            threadID: threadID,
            threadName: threadName,
            timestampMillis: timestampMillis ?? (1_700_000_000_000 + seq),
            elapsedNanos: elapsedNanos ?? (1_000 + seq)
        )
    }

    // MARK: - Archive surgery for the corruption suite

    /// Where the header ends and where each frame sits, decoded with the module's own reader so a
    /// test can flip exactly one byte inside exactly one frame.
    struct ArchiveLayout {
        let headerLength: Int
        let frames: [Range<Int>]
    }

    func archiveLayout(_ data: Data) throws -> ArchiveLayout {
        let header = try LogFileHeader.decode(from: data)
        var offset = header.headerLength
        var frames: [Range<Int>] = []
        while offset + LogFormat.frameHeaderLength <= data.count {
            let frameHeader = try LogFrameCodec.decodeHeader(data, offset: offset)
            let end = offset + LogFormat.frameHeaderLength + frameHeader.payloadLength
            frames.append(offset..<min(end, data.count))
            offset = end
        }
        return ArchiveLayout(headerLength: header.headerLength, frames: frames)
    }

    /// Writes `batches` (one frame each) through the real writer and returns the single file's bytes.
    func makeArchive(
        _ batches: [[LogRecord]],
        in child: String = "archive",
        config: LogKitConfig? = nil,
        seams: LogWriterSeams? = nil
    ) throws -> Data {
        let target = directory.appendingPathComponent(child, isDirectory: true)
        let store = try LogStore(
            directory: target,
            config: config ?? self.config!,
            seams: seams ?? makeSeams()
        )
        for batch in batches { store.append(batch) }
        store.flush()
        store.closeCurrentFile()
        let files = LogDirectory.existingFiles(in: target)
        guard files.count == 1 else { throw LogFormatError.truncated }
        return try Data(contentsOf: files[0].url)
    }

    /// Recomputes `headerCrc32` after a test tampered with the header tail — without this the file
    /// would fail the header CRC and the assertion would be about the wrong failure mode.
    func rewriteHeaderChecksum(_ data: inout Data, headerLength: Int) {
        data.setU32BE(LogFileHeader.headerChecksum(data, headerLength: headerLength), at: LogFormat.headerCrcOffset)
    }

    /// Patches one `UInt32` field of a frame header and re-seals its CRC, so a length test exercises
    /// the *bound* rather than the checksum.
    func patchFrameHeader(
        _ data: Data,
        frameOffset: Int,
        fieldOffset: Int,
        value: UInt32
    ) -> Data {
        var copy = data
        copy.setU32BE(value, at: frameOffset + fieldOffset)
        let crc = Crc32.checksum(copy, from: frameOffset, to: frameOffset + LogFormat.frameHeaderLength - 4)
        copy.setU32BE(crc, at: frameOffset + LogFormat.frameHeaderLength - 4)
        return copy
    }

    /// A stable, human-readable name for the handful of `LogFormatError` cases the tests assert on.
    /// `LogFormatError` is published API and deliberately not `Equatable`, so a `switch` here is the
    /// least invasive way to keep the assertions readable.
    func errorKind(_ error: any Error) -> String {
        guard let format = error as? LogFormatError else { return "other(\(error))" }
        switch format {
        case .truncated: return "truncated"
        case .badMagic: return "badMagic"
        case let .unsupportedVersion(version): return "unsupportedVersion(\(version))"
        case let .unsupportedAlgorithm(id, kind): return "unsupportedAlgorithm(\(kind),\(id))"
        case let .keyIDMismatch(expected, found): return "keyIDMismatch(expected:\(expected),found:\(found))"
        case .invalidRecipientKey: return "invalidRecipientKey"
        case .decryptionFailed: return "decryptionFailed"
        case .corruptRecord: return "corruptRecord"
        }
    }

    // MARK: - Zip

    struct ZipTestEntry {
        let name: String
        let contents: Data
        let method: UInt16
        let crc: UInt32
    }

    /// Reads a zip through its **central directory**, then each local header it points at.
    ///
    /// Independent of `LogExportArchive`'s arithmetic on purpose: the question is "would `unzip`
    /// see these entries", not "does the writer agree with itself". It also cross-checks that the
    /// central directory and the local headers agree on the name, and that every entry's CRC matches
    /// its bytes — the two things a truncated or half-written archive gets wrong.
    func readZip(_ data: Data) throws -> [ZipTestEntry] {
        guard data.count >= 22 else { throw LogFormatError.truncated }
        var trailer = LittleEndianReader(data, offset: data.count - 22)
        guard try trailer.u32() == 0x0605_4B50 else { throw LogFormatError.badMagic }
        _ = try trailer.u16() // this disk
        _ = try trailer.u16() // disk with the central directory
        let entriesOnDisk = Int(try trailer.u16())
        let total = Int(try trailer.u16())
        let centralSize = Int(try trailer.u32())
        let centralOffset = Int(try trailer.u32())
        let commentLength = Int(try trailer.u16())
        XCTAssertEqual(entriesOnDisk, total)
        XCTAssertEqual(commentLength, 0, "the writer never emits an archive comment")
        XCTAssertEqual(
            centralOffset + centralSize,
            data.count - 22,
            "the central directory must end exactly where the end-of-central-directory record starts"
        )

        var entries: [ZipTestEntry] = []
        var cursor = centralOffset
        for _ in 0..<total {
            var entry = LittleEndianReader(data, offset: cursor)
            guard try entry.u32() == 0x0201_4B50 else { throw LogFormatError.badMagic }
            try entry.skip(6) // version made by, version needed, flags
            let method = try entry.u16()
            try entry.skip(4) // time, date
            let crc = try entry.u32()
            let compressed = Int(try entry.u32())
            let uncompressed = Int(try entry.u32())
            let nameLength = Int(try entry.u16())
            let extraLength = Int(try entry.u16())
            let entryCommentLength = Int(try entry.u16())
            try entry.skip(8) // disk number start, internal attributes, external attributes
            let localOffset = Int(try entry.u32())
            let name = String(decoding: try entry.bytes(nameLength), as: UTF8.self)
            try entry.skip(extraLength + entryCommentLength)
            cursor = entry.offset

            var local = LittleEndianReader(data, offset: localOffset)
            guard try local.u32() == 0x0403_4B50 else { throw LogFormatError.badMagic }
            try local.skip(22) // version, flags, method, time, date, crc, both sizes
            let localNameLength = Int(try local.u16())
            let localExtraLength = Int(try local.u16())
            let localName = String(decoding: try local.bytes(localNameLength), as: UTF8.self)
            try local.skip(localExtraLength)
            let contents = try local.bytes(compressed)

            XCTAssertEqual(localName, name, "central directory and local header disagree on the name")
            XCTAssertEqual(compressed, uncompressed, "entries are stored, not deflated")
            XCTAssertEqual(
                Crc32.checksum(contents, from: 0, to: contents.count),
                crc,
                "entry CRC does not match its bytes"
            )
            entries.append(ZipTestEntry(name: name, contents: contents, method: method, crc: crc))
        }
        return entries
    }
}

/// Parks the **writer queue** inside a value seam so a test can decide exactly when the queue drains.
///
/// Sleeping is not an option: the queue-overflow assertions are about what is *still pending* while
/// the writer is not draining, and no sleep can make that deterministic. The seam only stalls on a
/// non-main thread — `LogKit.log` reads the same seams on the caller's thread, which must stay fast.
final class WriterStall {
    /// Signalled once the writer is parked. Wait on it before asserting anything about the queue.
    let entered = DispatchSemaphore(value: 0)

    private let release = DispatchSemaphore(value: 0)
    private let claimLock = NSLock()
    private var claimed = false

    func stallWriterOnce() {
        guard !Thread.isMainThread else { return }
        claimLock.lock()
        let first = !claimed
        if first { claimed = true }
        claimLock.unlock()
        guard first else { return }
        entered.signal()
        // A generous ceiling: if a test forgets to release, the writer eventually resumes instead
        // of hanging the whole run.
        _ = release.wait(timeout: .now() + 30)
    }

    func releaseWriter() {
        release.signal()
    }
}

extension Data {
    func u32BE(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        return UInt32(self[base]) << 24
            | UInt32(self[base + 1]) << 16
            | UInt32(self[base + 2]) << 8
            | UInt32(self[base + 3])
    }

    mutating func setU32BE(_ value: UInt32, at offset: Int) {
        let base = startIndex + offset
        self[base] = UInt8(truncatingIfNeeded: value >> 24)
        self[base + 1] = UInt8(truncatingIfNeeded: value >> 16)
        self[base + 2] = UInt8(truncatingIfNeeded: value >> 8)
        self[base + 3] = UInt8(truncatingIfNeeded: value)
    }

    /// Flips every bit of one byte — the smallest corruption that must be noticed.
    mutating func flipByte(at offset: Int) {
        let base = startIndex + offset
        self[base] ^= 0xFF
    }

    func byte(at offset: Int) -> UInt8 {
        self[startIndex + offset]
    }
}
