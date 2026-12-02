import CryptoKit
import Foundation

/// Reads a `LKF1` archive back, given the recipient private key.
///
/// The iOS counterpart of Android's `tools/logkit-decrypt`, and deliberately the same recovery
/// policy, because the two must agree on what a damaged file means:
///
///  - An unusable header makes the whole file unusable — no partial-header recovery (the header is
///    a few hundred bytes written in one go).
///  - A `keyID` mismatch means "wrong key", not "bad format".
///  - A frame that fails authentication is **skipped** (one lost frame, not a lost file).
///  - A frame header that fails its CRC triggers a byte-by-byte resync scan for the next `LKFR`
///    whose CRC checks out, instead of declaring the file corrupt.
///  - Length fields are never used to seek or allocate before their CRC passed.
///
/// Still missing versus Android: a standalone decrypt CLI. This is an in-module reader, so a
/// support engineer needs a small app (or a `swift` one-liner importing this module) — see
/// `docs/ios-architecture.md`'s differences list.
public enum LogArchiveReader {
    /// Notes about how much of a file had to be salvaged. `LogArchiveReader.read` throws these
    /// away on purpose; the diagnostics path returns them alongside the records.
    public struct Diagnostics: Equatable, Sendable {
        public let records: [DecodedLogRecord]
        public let frames: Int
        public let resyncs: Int
        public let authenticationFailures: Int
        public let truncatedTailBytes: Int

        public init(
            records: [DecodedLogRecord],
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
    }

    /// Header-only read: key id + metadata, no private key needed.
    ///
    /// This is the "triage" path — it answers "is this the right archive, which build wrote it"
    /// without touching the ciphertext, which is exactly why those fields are in the clear.
    public static func header(url: URL) throws -> (keyID: UInt32, metadata: [String: String], formatVersion: UInt8) {
        let data = try Data(contentsOf: url)
        let header = try LogFileHeader.decode(from: data)
        return (header.keyID, header.metadata, header.formatVersion)
    }

    public static func read(
        url: URL,
        privateKey: P256.KeyAgreement.PrivateKey
    ) throws -> [DecodedLogRecord] {
        try read(data: try Data(contentsOf: url), privateKey: privateKey)
    }

    public static func read(
        data: Data,
        privateKey: P256.KeyAgreement.PrivateKey
    ) throws -> [DecodedLogRecord] {
        try decode(data: data, privateKey: privateKey).records
    }

    /// The full result: records plus what had to be skipped to get them. Every `LogRecord` field
    /// survives here (the public `DecodedLogRecord` deliberately exposes only the four a host
    /// needs, because that shape is published API).
    static func readDetailed(
        url: URL,
        privateKey: P256.KeyAgreement.PrivateKey
    ) throws -> (header: LogFileHeader, records: [LogRecord], diagnostics: Diagnostics) {
        try readDetailed(data: try Data(contentsOf: url), privateKey: privateKey)
    }

    static func readDetailed(
        data: Data,
        privateKey: P256.KeyAgreement.PrivateKey
    ) throws -> (header: LogFileHeader, records: [LogRecord], diagnostics: Diagnostics) {
        let header = try validatedHeader(data)
        let contentKey = try header.unwrapContentKey(privateKey: privateKey)
        let scan = scan(data: data, header: header, contentKey: contentKey)
        return (header, scan.records, scan.diagnostics)
    }

    /// Decodes the header and rejects anything this build cannot read *before* touching ciphertext.
    private static func validatedHeader(_ data: Data) throws -> LogFileHeader {
        let header = try LogFileHeader.decode(from: data)
        guard header.formatVersion == LogFormat.formatVersion else {
            throw LogFormatError.unsupportedVersion(header.formatVersion)
        }
        guard header.kemID == LogFormat.kemIDECIESP256 else {
            throw LogFormatError.unsupportedAlgorithm(id: header.kemID, kind: "KEM")
        }
        guard header.aeadID == LogFormat.aeadIDAES256GCM else {
            throw LogFormatError.unsupportedAlgorithm(id: header.aeadID, kind: "AEAD")
        }
        guard header.compressionID == LogFormat.compressionIDRawDeflate else {
            throw LogFormatError.unsupportedAlgorithm(id: header.compressionID, kind: "compression")
        }
        return header
    }

    /// Full-field records, for tests and for callers that need `seq`/thread identity. Internal
    /// because `DecodedLogRecord` is the published shape.
    static func decode(
        data: Data,
        privateKey: P256.KeyAgreement.PrivateKey
    ) throws -> (records: [DecodedLogRecord], diagnostics: Diagnostics) {
        let header = try validatedHeader(data)
        let contentKey = try header.unwrapContentKey(privateKey: privateKey)
        let scan = scan(data: data, header: header, contentKey: contentKey)
        let publicRecords = scan.records.map {
            DecodedLogRecord(
                level: $0.level,
                tag: $0.tag,
                message: $0.message,
                timestampMillis: $0.timestampMillis
            )
        }
        return (publicRecords, scan.diagnostics)
    }

    // MARK: - Scanning

    private struct ScanResult {
        var records: [LogRecord] = []
        var resyncs = 0
        var authenticationFailures = 0
        var truncatedTailBytes = 0
        var frames = 0

        var diagnostics: Diagnostics {
            Diagnostics(
                records: [],
                frames: frames,
                resyncs: resyncs,
                authenticationFailures: authenticationFailures,
                truncatedTailBytes: truncatedTailBytes
            )
        }
    }

    private static func scan(data: Data, header: LogFileHeader, contentKey: SymmetricKey) -> (
        records: [LogRecord],
        diagnostics: Diagnostics
    ) {
        var result = ScanResult()
        var offset = header.headerLength
        let frameHeaderLength = LogFormat.frameHeaderLength

        while true {
            let remaining = data.count - offset
            if remaining < frameHeaderLength {
                result.truncatedTailBytes = max(0, remaining)
                break
            }
            let frameHeader: LogFrameHeader
            do {
                frameHeader = try LogFrameCodec.decodeHeader(data, offset: offset)
            } catch {
                guard let resyncOffset = findNextValidFrame(data, from: offset + 1) else {
                    result.truncatedTailBytes = max(0, remaining)
                    break
                }
                result.resyncs += 1
                offset = resyncOffset
                continue
            }
            if offset + frameHeaderLength + frameHeader.payloadLength > data.count {
                result.truncatedTailBytes = max(0, remaining)
                break
            }
            if frameHeader.plaintextLength > LogFormat.maxPlaintextBytes {
                // The recipient public key ships inside the app, so anyone can build a
                // syntactically valid frame. This bound rejects "valid but absurd" input instead
                // of discovering it while inflating.
                result.authenticationFailures += 1
                offset += frameHeaderLength + frameHeader.payloadLength
                continue
            }
            do {
                let plaintext = try LogFrameCodec.open(
                    contentKey: contentKey,
                    nonceSalt: header.nonceSalt,
                    header: frameHeader,
                    data: data,
                    headerOffset: offset
                )
                result.records.append(contentsOf: try decodeRecords(plaintext, count: frameHeader.recordCount))
                result.frames += 1
            } catch {
                result.authenticationFailures += 1
            }
            offset += frameHeaderLength + frameHeader.payloadLength
        }

        return (result.records, result.diagnostics)
    }

    private static func decodeRecords(_ plaintext: Data, count: Int) throws -> [LogRecord] {
        var offset = 0
        var records: [LogRecord] = []
        records.reserveCapacity(count)
        for index in 0..<count {
            // A frame claims its record count, and the last of them may be cut short by a
            // truncated payload — keep what is complete rather than discarding the frame.
            guard offset < plaintext.count else {
                if index > 0 { return records }
                throw LogFormatError.corruptRecord
            }
            do {
                records.append(try LogRecordCodec.decode(plaintext, offset: &offset))
            } catch {
                if index == 0 { throw error }
                return records
            }
        }
        return records
    }

    private static func findNextValidFrame(_ data: Data, from start: Int) -> Int? {
        var candidate = start
        while candidate + LogFormat.frameHeaderLength <= data.count {
            if (try? LogFrameCodec.decodeHeader(data, offset: candidate)) != nil { return candidate }
            candidate += 1
        }
        return nil
    }
}
