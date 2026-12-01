import CryptoKit
import Foundation

/// Reads an archive back, given the recipient private key.
///
/// The iOS counterpart of Android's `tools/logkit-decrypt` — with one big gap: this is an
/// in-module reader with no CLI, so a support engineer needs a small app (or a `swift` one-liner
/// importing this module) to use it. A standalone decrypt CLI is a TODO; see
/// `ios/README.md`'s differences list.
public enum LogArchiveReader {
    /// Header-only read: key id + metadata, no private key needed.
    ///
    /// This is the "triage" path — it answers "is this the right archive, which build wrote it"
    /// without touching the ciphertext, which is exactly why those fields are in the clear.
    public static func header(url: URL) throws -> (keyID: UInt32, metadata: [String: String], formatVersion: UInt8) {
        let data = try Data(contentsOf: url)
        let header = try LogFileHeader.decode(from: data)
        return (header.keyID, header.metadata, LogFormat.formatVersion)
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
        let header = try LogFileHeader.decode(from: data)
        let contentKey = try header.unwrapContentKey(privateKey: privateKey)

        var reader = ByteReader(data, offset: header.headerLength)
        var records: [DecodedLogRecord] = []
        var frameCounter: UInt64 = 0

        while reader.remaining >= 5 {
            let payloadLength = Int(try reader.u32())
            guard payloadLength >= 1, payloadLength <= reader.remaining else {
                throw LogFormatError.truncated
            }
            let flags = try reader.u8()
            let sealed = try reader.bytes(payloadLength - 1)
            let nonce = LogCrypto.nonce(prefix: header.wrapNonce, counter: frameCounter)
            frameCounter += 1

            var plaintext = try LogCrypto.open(sealed, using: contentKey, nonce: nonce)
            if flags & LogFormat.flagCompressed != 0 {
                plaintext = try LogCompression.decompress(plaintext)
            }
            records.append(try LogRecordCodec.decode(plaintext))
        }
        return records
    }
}
