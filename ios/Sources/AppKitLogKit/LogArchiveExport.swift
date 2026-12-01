import CryptoKit
import Foundation

/// One record as an offline tool sees it: every field on disk, not just the four a host needs.
///
/// `DecodedLogRecord` is the published *host* shape and deliberately hides `seq`/thread identity.
/// A decrypt CLI cannot work with that: `--verify-seq` compares `seq` across files, and the human
/// output has to show the thread that wrote the line. Hence this second, wider type — same
/// underlying `LogRecord`, different audience.
public struct LogArchiveRecord: Equatable, Sendable {
    public let seq: Int64
    public let timestampMillis: Int64
    public let elapsedNanos: Int64
    public let threadID: Int32
    public let threadName: String
    public let level: LogLevel
    public let tag: String
    public let message: String

    public init(
        seq: Int64,
        timestampMillis: Int64,
        elapsedNanos: Int64,
        threadID: Int32,
        threadName: String,
        level: LogLevel,
        tag: String,
        message: String
    ) {
        self.seq = seq
        self.timestampMillis = timestampMillis
        self.elapsedNanos = elapsedNanos
        self.threadID = threadID
        self.threadName = threadName
        self.level = level
        self.tag = tag
        self.message = message
    }
}

/// What a scan had to skip to produce its records. Mirrors Android's `LogFileDecoder` diagnostics
/// so a support engineer reads the same words on both platforms.
public struct LogArchiveScan: Equatable, Sendable {
    public let records: [LogArchiveRecord]
    /// How many frames were authenticated successfully.
    public let frames: Int
    /// Byte-by-byte resyncs after a frame header failed its CRC.
    public let resyncs: Int
    /// Frames that failed AEAD authentication and were dropped (one lost frame, not a lost file).
    public let authenticationFailures: Int
    /// Bytes at the tail that could not form a complete frame.
    public let truncatedTailBytes: Int

    public init(
        records: [LogArchiveRecord],
        frames: Int,
        resyncs: Int,
        authenticationFailures: Int,
        truncatedTailBytes: Int
    ) {
        self.records = records
        self.frames = frames
        self.resyncs = resyncs
        self.authenticationFailures = authenticationFailures
        self.truncatedTailBytes = truncatedTailBytes
    }

    /// `true` when the file was not fully clean — what the CLI prints to stderr.
    public var hasDiagnostics: Bool {
        resyncs > 0 || authenticationFailures > 0 || truncatedTailBytes > 0
    }
}

extension LogArchiveReader {
    /// Full-field read for tooling (the offline decrypt CLI). Throws the same errors as
    /// `read(url:privateKey:)`; the difference is only the payload width.
    public static func scan(
        url: URL,
        privateKey: P256.KeyAgreement.PrivateKey
    ) throws -> LogArchiveScan {
        try scan(data: try Data(contentsOf: url), privateKey: privateKey)
    }

    public static func scan(
        data: Data,
        privateKey: P256.KeyAgreement.PrivateKey
    ) throws -> LogArchiveScan {
        let detailed = try readDetailed(data: data, privateKey: privateKey)
        return LogArchiveScan(
            records: detailed.records.map {
                LogArchiveRecord(
                    seq: $0.seq,
                    timestampMillis: $0.timestampMillis,
                    elapsedNanos: $0.elapsedNanos,
                    threadID: $0.threadID,
                    threadName: $0.threadName,
                    level: $0.level,
                    tag: $0.tag,
                    message: $0.message
                )
            },
            frames: detailed.diagnostics.frames,
            resyncs: detailed.diagnostics.resyncs,
            authenticationFailures: detailed.diagnostics.authenticationFailures,
            truncatedTailBytes: detailed.diagnostics.truncatedTailBytes
        )
    }
}
