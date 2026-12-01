import CryptoKit
import Foundation

/// The encrypted per-file header.
///
/// The header is written **in the clear** because it contains no secret — only *which* key the
/// content key was wrapped for, plus caller metadata. That is what lets a support engineer
/// triage an archive (device model, app version) without the private key, which is the whole
/// point of putting `metadata` in a header rather than inside the encrypted stream.
struct LogFileHeader {
    let keyID: UInt32
    let wrapNonce: Data
    let wrappedContentKey: Data
    let ephemeralPublicKey: Data
    let metadata: [String: String]
    let headerLength: Int

    /// Builds a header for a brand-new file, generating that file's content key.
    ///
    /// One content key **per file**, wrapped once per file: a single long-lived key would mean
    /// one compromise decrypts every archive ever written.
    static func make(
        recipient: P256.KeyAgreement.PublicKey,
        keyID: UInt32,
        metadata: [String: String]
    ) throws -> (header: LogFileHeader, contentKey: SymmetricKey) {
        let contentKey = SymmetricKey(size: .bits256)
        let contentKeyData = contentKey.withUnsafeBytes { Data($0) }

        let ephemeral = P256.KeyAgreement.PrivateKey()
        let sharedSecret = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
        let wrapNonce = Data((0..<LogFormat.wrapNonceLength).map { _ in UInt8.random(in: 0...255) })
        let kek = LogCrypto.wrapKey(sharedSecret: sharedSecret, salt: wrapNonce)
        let sealed = try AES.GCM.seal(
            contentKeyData,
            using: kek,
            nonce: try AES.GCM.Nonce(data: wrapNonce)
        )
        let wrapped = sealed.ciphertext + sealed.tag

        let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        let rawLength = LogFormat.fixedHeaderLength + metadataData.count
        let aligned = (rawLength + LogFormat.headerAlignment - 1) / LogFormat.headerAlignment
            * LogFormat.headerAlignment

        var writer = ByteWriter()
        writer.bytes(Data(LogFormat.magic))
        writer.u8(LogFormat.formatVersion)
        writer.u8(LogFormat.kemID)
        writer.u8(LogFormat.aeadID)
        writer.u8(LogFormat.compressionID)
        writer.u32(UInt32(aligned))
        writer.u32(keyID)
        writer.bytes(wrapNonce)
        writer.bytes(wrapped)
        writer.bytes(ephemeral.publicKey.x963Representation)
        writer.u32(UInt32(metadataData.count))
        writer.bytes(metadataData)
        writer.bytes(Data(repeating: 0, count: aligned - rawLength))

        let header = LogFileHeader(
            keyID: keyID,
            wrapNonce: wrapNonce,
            wrappedContentKey: wrapped,
            ephemeralPublicKey: ephemeral.publicKey.x963Representation,
            metadata: metadata,
            headerLength: aligned
        )
        precondition(writer.data.count == aligned, "header layout drifted from headerLength")
        return (header, contentKey)
    }

    /// Re-serializes an existing header (the reader's round-trip check).
    func encoded() -> Data {
        var writer = ByteWriter()
        writer.bytes(Data(LogFormat.magic))
        writer.u8(LogFormat.formatVersion)
        writer.u8(LogFormat.kemID)
        writer.u8(LogFormat.aeadID)
        writer.u8(LogFormat.compressionID)
        writer.u32(UInt32(headerLength))
        writer.u32(keyID)
        writer.bytes(wrapNonce)
        writer.bytes(wrappedContentKey)
        writer.bytes(ephemeralPublicKey)
        let metadataData = (try? JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])) ?? Data()
        writer.u32(UInt32(metadataData.count))
        writer.bytes(metadataData)
        let used = writer.data.count
        if used < headerLength {
            writer.bytes(Data(repeating: 0, count: headerLength - used))
        }
        return writer.data
    }

    static func decode(from data: Data) throws -> LogFileHeader {
        var reader = ByteReader(data)
        let magic = try reader.bytes(4)
        guard Array(magic) == LogFormat.magic else { throw LogFormatError.badMagic }
        let version = try reader.u8()
        guard version == LogFormat.formatVersion else {
            throw LogFormatError.unsupportedVersion(version)
        }
        let kem = try reader.u8()
        guard kem == LogFormat.kemID else {
            throw LogFormatError.unsupportedAlgorithm(id: kem, kind: "KEM")
        }
        let aead = try reader.u8()
        guard aead == LogFormat.aeadID else {
            throw LogFormatError.unsupportedAlgorithm(id: aead, kind: "AEAD")
        }
        let compression = try reader.u8()
        guard compression == LogFormat.compressionID else {
            throw LogFormatError.unsupportedAlgorithm(id: compression, kind: "compression")
        }
        let headerLength = Int(try reader.u32())
        guard headerLength >= LogFormat.fixedHeaderLength, headerLength <= data.count else {
            throw LogFormatError.truncated
        }
        let keyID = try reader.u32()
        let wrapNonce = try reader.bytes(LogFormat.wrapNonceLength)
        let wrapped = try reader.bytes(LogFormat.contentKeyLength + LogFormat.tagLength)
        let ephemeral = try reader.bytes(LogFormat.ephemeralKeyLength)
        let metadataLength = Int(try reader.u32())
        let metadataData = try reader.bytes(min(metadataLength, max(0, headerLength - LogFormat.fixedHeaderLength)))
        let metadata =
            (try? JSONSerialization.jsonObject(with: metadataData)) as? [String: String] ?? [:]
        return LogFileHeader(
            keyID: keyID,
            wrapNonce: wrapNonce,
            wrappedContentKey: wrapped,
            ephemeralPublicKey: ephemeral,
            metadata: metadata,
            headerLength: headerLength
        )
    }

    /// Recovers the file's content key with the recipient private key.
    func unwrapContentKey(privateKey: P256.KeyAgreement.PrivateKey) throws -> SymmetricKey {
        let derivedID = LogCrypto.sha256Prefix4(privateKey.publicKey.derRepresentation)
        guard derivedID == keyID else {
            throw LogFormatError.keyIDMismatch(expected: derivedID, found: keyID)
        }
        let ephemeral: P256.KeyAgreement.PublicKey
        do {
            ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: ephemeralPublicKey)
        } catch {
            throw LogFormatError.invalidRecipientKey
        }
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: ephemeral)
        let kek = LogCrypto.wrapKey(sharedSecret: shared, salt: wrapNonce)
        let opened = try LogCrypto.open(
            wrappedContentKey,
            using: kek,
            nonce: try AES.GCM.Nonce(data: wrapNonce)
        )
        guard opened.count == LogFormat.contentKeyLength else {
            throw LogFormatError.decryptionFailed
        }
        return SymmetricKey(data: opened)
    }
}

/// Serializes one record into the frame plaintext.
enum LogRecordCodec {
    static func encode(_ record: LogRecord) -> Data {
        var writer = ByteWriter()
        writer.u8(UInt8(record.level.rawValue))
        writer.u64(UInt64(max(0, record.timestampMillis)))
        let tag = Data(record.tag.utf8)
        writer.u16(UInt16(min(tag.count, Int(UInt16.max))))
        writer.bytes(tag.prefix(Int(UInt16.max)))
        let message = Data(record.message.utf8)
        writer.u32(UInt32(min(message.count, Int(UInt32.max))))
        writer.bytes(message.prefix(Int(UInt32.max)))
        return writer.data
    }

    static func decode(_ data: Data) throws -> DecodedLogRecord {
        var reader = ByteReader(data)
        let levelRaw = try reader.u8()
        guard let level = LogLevel(rawValue: Int(levelRaw)) else { throw LogFormatError.corruptRecord }
        let timestamp = try reader.u64()
        let tagLength = Int(try reader.u16())
        let tag = try reader.bytes(tagLength)
        let messageLength = Int(try reader.u32())
        let message = try reader.bytes(messageLength)
        return DecodedLogRecord(
            level: level,
            tag: String(decoding: tag, as: UTF8.self),
            message: String(decoding: message, as: UTF8.self),
            timestampMillis: Int64(timestamp)
        )
    }
}
