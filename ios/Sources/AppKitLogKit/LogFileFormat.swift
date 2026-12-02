import CryptoKit
import Foundation

/// The per-file header — 64 fixed bytes plus a variable tail, aligned to 16, **in the clear**.
///
/// It contains no secret: only *which* key the content key was wrapped for, plus caller metadata.
/// That is what lets a support engineer triage an archive (device model, app version) without the
/// private key, which is the whole reason `metadata` lives in the header rather than inside the
/// encrypted stream. ⚠️ Because it is plaintext, `metadata` must never carry PII.
struct LogFileHeader {
    let formatVersion: UInt8
    let kemID: UInt8
    let aeadID: UInt8
    let compressionID: UInt8
    let keyID: UInt32
    let nonceSalt: Data
    let createdAtWallMillis: Int64
    let createdAtElapsedNanos: Int64
    let fileSeq: Int64
    let pid: Int32
    let processTag: String
    let wrappedKey: Data
    let metadata: [String: String]
    let headerLength: Int

    /// Builds a header for a brand-new file, generating that file's content key.
    ///
    /// One content key **per file**, wrapped once per file: a single long-lived key would mean
    /// one compromise decrypts every archive ever written.
    static func make(
        recipient: P256.KeyAgreement.PublicKey,
        keyID: UInt32,
        metadata: [String: String],
        fileSeq: Int64,
        wallMillis: Int64,
        elapsedNanos: Int64,
        pid: Int32,
        processTag: String,
        random: LogRandom
    ) throws -> (header: LogFileHeader, contentKey: SymmetricKey) {
        let contentKeyData = LogCrypto.generateContentKey(random: random)
        guard contentKeyData.count == LogFormat.contentKeyLength else { throw LogFormatError.decryptionFailed }
        let wrappedKey = try LogCrypto.wrap(
            recipient: recipient,
            contentKey: contentKeyData,
            keyID: keyID,
            fileSeq: fileSeq,
            random: random
        )
        var nonceSalt = random.bytes(LogFormat.nonceSaltLength)
        if nonceSalt.count != LogFormat.nonceSaltLength {
            nonceSalt = Data(repeating: 0, count: LogFormat.nonceSaltLength)
        }

        let header = LogFileHeader(
            formatVersion: LogFormat.formatVersion,
            kemID: LogFormat.kemIDECIESP256,
            aeadID: LogFormat.aeadIDAES256GCM,
            compressionID: LogFormat.compressionIDRawDeflate,
            keyID: keyID,
            nonceSalt: nonceSalt,
            createdAtWallMillis: wallMillis,
            createdAtElapsedNanos: elapsedNanos,
            fileSeq: fileSeq,
            pid: pid,
            processTag: processTag,
            wrappedKey: wrappedKey,
            metadata: metadata,
            headerLength: encodedLength(
                processTag: processTag,
                wrappedKeyLength: wrappedKey.count,
                metadata: metadata
            )
        )
        return (header, SymmetricKey(data: contentKeyData))
    }

    /// Re-serializes an existing header (the writer's and the reader's single source of layout).
    ///
    /// `headerLength` is preserved from the instance (a decoded header must re-encode to the same
    /// length, padding included), but a header whose recorded length is too small for its own tail
    /// is widened instead of being emitted half-written — a truncated header would make the file
    /// unreadable with no way to notice until someone tries to decrypt it.
    func encoded() -> Data {
        let processTagBytes = Data(processTag.utf8)
        let metadataBytes = Self.encodeMetadata(metadata)
        let minimumLength = LogFormat.fixedHeaderLength + processTagBytes.count + wrappedKey.count + metadataBytes.count
        let length = max(headerLength, minimumLength)

        var writer = ByteWriter()
        writer.bytes(Data(LogFormat.magic))
        writer.u8(formatVersion)
        writer.u8(kemID)
        writer.u8(aeadID)
        writer.u8(compressionID)
        writer.u32(UInt32(length))
        writer.u32(keyID)
        writer.bytes(nonceSalt)
        writer.i64(createdAtWallMillis)
        writer.i64(createdAtElapsedNanos)
        writer.i64(fileSeq)
        writer.i32(pid)
        writer.u16(UInt16(min(processTagBytes.count, 0xFFFF)))
        writer.u16(UInt16(min(wrappedKey.count, 0xFFFF)))
        writer.u16(UInt16(min(metadataBytes.count, 0xFFFF)))
        writer.u16(0) // reserved0
        let crcOffset = writer.count
        writer.u32(0) // headerCrc32, patched below
        writer.u32(0) // reserved1
        precondition(writer.count == LogFormat.fixedHeaderLength, "fixed header layout drifted: \(writer.count)")

        writer.bytes(processTagBytes)
        writer.bytes(wrappedKey)
        writer.bytes(metadataBytes)
        writer.zeros(max(0, length - writer.count))

        var data = writer.data
        let crc = Self.headerChecksum(data, headerLength: data.count)
        write(crc, at: crcOffset, into: &data)
        return data
    }

    /// Parses and CRC-checks the header. Business decisions (is this version supported?) are the
    /// caller's — a header that fails here means the file is unusable from its first byte, and no
    /// partial header recovery is attempted (the header is a few hundred bytes written in one go).
    ///
    /// A CRC mismatch is reported as `.truncated` rather than a dedicated case: `LogFormatError` is
    /// published API and adding a case breaks every consumer's exhaustive `switch`. To a caller
    /// the distinction is irrelevant anyway — both mean "this file is not readable".
    static func decode(from data: Data) throws -> LogFileHeader {
        guard data.count >= LogFormat.fixedHeaderLength else { throw LogFormatError.truncated }
        var reader = ByteReader(data)
        let magic = try reader.bytes(4)
        guard Array(magic) == LogFormat.magic else { throw LogFormatError.badMagic }
        let formatVersion = try reader.u8()
        let kemID = try reader.u8()
        let aeadID = try reader.u8()
        let compressionID = try reader.u8()
        let headerLength = Int(try reader.u32())
        guard headerLength >= LogFormat.fixedHeaderLength, headerLength <= data.count else {
            throw LogFormatError.truncated
        }
        let keyID = try reader.u32()
        let nonceSalt = try reader.bytes(LogFormat.nonceSaltLength)
        let createdAtWallMillis = try reader.i64()
        let createdAtElapsedNanos = try reader.i64()
        let fileSeq = try reader.i64()
        let pid = try reader.i32()
        let processTagLength = Int(try reader.u16())
        let wrappedKeyLength = Int(try reader.u16())
        let metadataLength = Int(try reader.u16())
        _ = try reader.u16() // reserved0
        let storedCrc = try reader.u32()
        _ = try reader.u32() // reserved1
        precondition(reader.offset == LogFormat.fixedHeaderLength)

        guard storedCrc == headerChecksum(data, headerLength: headerLength) else {
            throw LogFormatError.truncated
        }
        let tailLength = processTagLength + wrappedKeyLength + metadataLength
        guard LogFormat.fixedHeaderLength + tailLength <= headerLength else { throw LogFormatError.truncated }

        let processTag = String(decoding: try reader.bytes(processTagLength), as: UTF8.self)
        let wrappedKey = try reader.bytes(wrappedKeyLength)
        let metadataBytes = try reader.bytes(metadataLength)

        return LogFileHeader(
            formatVersion: formatVersion,
            kemID: kemID,
            aeadID: aeadID,
            compressionID: compressionID,
            keyID: keyID,
            nonceSalt: nonceSalt,
            createdAtWallMillis: createdAtWallMillis,
            createdAtElapsedNanos: createdAtElapsedNanos,
            fileSeq: fileSeq,
            pid: pid,
            processTag: processTag,
            wrappedKey: wrappedKey,
            metadata: decodeMetadata(metadataBytes),
            headerLength: headerLength
        )
    }

    /// Recovers the file's content key with the recipient private key.
    func unwrapContentKey(privateKey: P256.KeyAgreement.PrivateKey) throws -> SymmetricKey {
        let derivedID = LogCrypto.keyID(for: privateKey.publicKey)
        guard derivedID == keyID else {
            throw LogFormatError.keyIDMismatch(expected: derivedID, found: keyID)
        }
        let opened = try LogCrypto.unwrap(
            recipientPrivateKey: privateKey,
            wrappedKey: wrappedKey,
            keyID: keyID,
            fileSeq: fileSeq
        )
        guard opened.count == LogFormat.contentKeyLength else { throw LogFormatError.decryptionFailed }
        return SymmetricKey(data: opened)
    }

    // MARK: - Layout helpers

    /// `metadata` is `k=v\n` lines (not JSON) and sorted by key so the bytes are reproducible —
    /// decoding is order-insensitive, so Android's insertion order and this one interoperate.
    static func encodeMetadata(_ metadata: [String: String]) -> Data {
        guard !metadata.isEmpty else { return Data() }
        var out = Data()
        for key in metadata.keys.sorted() {
            out.append(Data("\(key)=\(metadata[key] ?? "")\n".utf8))
        }
        return out
    }

    static func decodeMetadata(_ bytes: Data) -> [String: String] {
        guard !bytes.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
            guard let index = line.firstIndex(of: "=") else { continue }
            out[String(line[line.startIndex..<index])] = String(line[line.index(after: index)...])
        }
        return out
    }

    static func encodedLength(
        processTag: String,
        wrappedKeyLength: Int,
        metadata: [String: String]
    ) -> Int {
        let raw = LogFormat.fixedHeaderLength
            + Data(processTag.utf8).count
            + wrappedKeyLength
            + encodeMetadata(metadata).count
        let alignment = LogFormat.headerAlignment
        return ((raw + alignment - 1) / alignment) * alignment
    }

    /// CRC covers `[0,56) ∪ [64,headerLength)` — it skips the CRC field itself and `reserved1`.
    static func headerChecksum(_ data: Data, headerLength: Int) -> UInt32 {
        var crc = Crc32()
        crc.update(data, from: 0, to: LogFormat.headerCrcOffset)
        crc.update(data, from: LogFormat.headerCrcResumeOffset, to: headerLength)
        return crc.checksum
    }

    private func write(_ value: UInt32, at offset: Int, into data: inout Data) {
        let base = data.startIndex + offset
        data[base] = UInt8(truncatingIfNeeded: value >> 24)
        data[base + 1] = UInt8(truncatingIfNeeded: value >> 16)
        data[base + 2] = UInt8(truncatingIfNeeded: value >> 8)
        data[base + 3] = UInt8(truncatingIfNeeded: value)
    }
}

/// Serializes one record into the frame plaintext.
///
/// `recordLen(4) | seq(8) | wallMillis(8) | elapsedNanos(8) | threadId(4) | level(1) |
///  tagLen(1) | threadNameLen(2) | msgLen(4) | tag‖threadName‖message`
///
/// The length prefix is what makes a *partially* recovered frame still yield its complete records.
enum LogRecordCodec {
    static let fixedLength = 8 + 8 + 8 + 4 + 1 + 1 + 2 + 4

    static func encode(_ record: LogRecord, maxMessageBytes: Int) -> Data {
        let tag = truncateUTF8(record.tag, maxBytes: LogFormat.maxTagBytes)
        let threadName = truncateUTF8(record.threadName, maxBytes: LogFormat.maxThreadNameBytes)
        let message = truncateUTF8(record.message, maxBytes: maxMessageBytes)

        var writer = ByteWriter()
        writer.u32(UInt32(fixedLength + tag.count + threadName.count + message.count))
        writer.i64(record.seq)
        writer.i64(record.timestampMillis)
        writer.i64(record.elapsedNanos)
        writer.i32(record.threadID)
        writer.u8(UInt8(truncatingIfNeeded: record.level.rawValue))
        writer.u8(UInt8(truncatingIfNeeded: tag.count))
        writer.u16(UInt16(truncatingIfNeeded: threadName.count))
        writer.u32(UInt32(message.count))
        writer.bytes(tag)
        writer.bytes(threadName)
        writer.bytes(message)
        return writer.data
    }

    /// Decodes one record at `offset`, advancing it past the record. Throws for a record that
    /// claims a length it does not have — the caller treats that as a corrupt frame.
    static func decode(_ data: Data, offset: inout Int) throws -> LogRecord {
        guard data.count - offset >= 4 else { throw LogFormatError.corruptRecord }
        var reader = ByteReader(data, offset: offset)
        let recordLength = Int(try reader.u32())
        guard recordLength >= fixedLength, offset + 4 + recordLength <= data.count else {
            throw LogFormatError.corruptRecord
        }
        let seq = try reader.i64()
        let wallMillis = try reader.i64()
        let elapsedNanos = try reader.i64()
        let threadID = try reader.i32()
        let levelRaw = try reader.u8()
        let tagLength = Int(try reader.u8())
        let threadNameLength = Int(try reader.u16())
        let messageLength = Int(try reader.u32())
        guard fixedLength + tagLength + threadNameLength + messageLength == recordLength else {
            throw LogFormatError.corruptRecord
        }
        let tag = try reader.bytes(tagLength)
        let threadName = try reader.bytes(threadNameLength)
        let message = try reader.bytes(messageLength)
        guard let level = LogLevel(rawValue: Int(levelRaw)) else { throw LogFormatError.corruptRecord }

        offset += 4 + recordLength
        return LogRecord(
            seq: seq,
            level: level,
            tag: String(decoding: tag, as: UTF8.self),
            message: String(decoding: message, as: UTF8.self),
            threadID: threadID,
            threadName: String(decoding: threadName, as: UTF8.self),
            timestampMillis: wallMillis,
            elapsedNanos: elapsedNanos
        )
    }

    /// Truncates at a UTF-8 scalar boundary — cutting mid-character would produce a record the
    /// other platform renders as a replacement glyph.
    static func truncateUTF8(_ value: String, maxBytes: Int) -> Data {
        let bytes = Array(value.utf8)
        guard bytes.count > maxBytes else { return Data(bytes) }
        var cut = maxBytes
        while cut > 0, cut < bytes.count, (bytes[cut] & 0b1100_0000) == 0b1000_0000 {
            cut -= 1
        }
        return Data(bytes[0..<cut])
    }
}

/// A frame's 40-byte header.
///
/// `frameMagic="LKFR"(4) | frameFlags(1) | rsv(3) | frameIndex(8) | firstRecordSeq(8) |
///  recordCount(4) | plaintextLen(4) | payloadLen(4) | headerCrc32(4)`
struct LogFrameHeader {
    let flags: UInt8
    let frameIndex: UInt64
    let firstRecordSeq: Int64
    let recordCount: Int
    let plaintextLength: Int
    let payloadLength: Int

    var isDeflated: Bool { flags & LogFormat.frameFlagDeflated != 0 }
}

/// One frame = 40-byte header + payload (deflate + AES-256-GCM of a record run).
///
/// Three invariants, identical to the Android writer's:
///  1. Each frame is deflated *and* sealed independently. Sharing one deflate stream across
///     frames would let a truncated tail destroy the rest of the file.
///  2. `nonce = nonceSalt ‖ frameIndex`; `frameIndex` strictly increases within a file, and the
///     writer never appends to an existing file, so a nonce can never repeat.
///  3. A `payloadLen` that has not passed the header CRC is never used to allocate or seek.
enum LogFrameCodec {
    static func encodeHeader(_ header: LogFrameHeader) -> Data {
        var writer = ByteWriter()
        writer.bytes(Data(LogFormat.frameMagic))
        writer.u8(header.flags)
        writer.zeros(3) // reserved
        writer.u64(header.frameIndex)
        writer.i64(header.firstRecordSeq)
        writer.u32(UInt32(header.recordCount))
        writer.u32(UInt32(header.plaintextLength))
        writer.u32(UInt32(header.payloadLength))
        let crc = Crc32.checksum(writer.data, from: 0, to: 36)
        writer.u32(crc)
        precondition(writer.count == LogFormat.frameHeaderLength, "frame header layout drifted")
        return writer.data
    }

    static func decodeHeader(_ data: Data, offset: Int) throws -> LogFrameHeader {
        guard offset >= 0, offset + LogFormat.frameHeaderLength <= data.count else {
            throw LogFormatError.truncated
        }
        var reader = ByteReader(data, offset: offset)
        let magic = try reader.bytes(4)
        guard Array(magic) == LogFormat.frameMagic else { throw LogFormatError.badMagic }
        let flags = try reader.u8()
        _ = try reader.bytes(3) // reserved
        let frameIndex = try reader.u64()
        let firstRecordSeq = try reader.i64()
        let recordCount = Int(try reader.u32())
        let plaintextLength = Int(try reader.u32())
        let payloadLength = Int(try reader.u32())
        let storedCrc = try reader.u32()

        let expected = Crc32.checksum(data, from: offset, to: offset + 36)
        guard storedCrc == expected else { throw LogFormatError.truncated }
        guard payloadLength >= 0, payloadLength <= LogFormat.maxPlaintextBytes + LogFormat.tagLength else {
            throw LogFormatError.truncated
        }
        guard plaintextLength >= 0, plaintextLength <= LogFormat.maxPlaintextBytes else {
            throw LogFormatError.truncated
        }
        // `recordCount` and `plaintextLength` are independent fields and the header CRC only
        // proves the bytes were not damaged — not that this app wrote them, because the
        // recipient public key ships inside the framework, so anyone can mint a frame whose
        // header CRC is right and whose payload authenticates.
        //
        // Without this check `recordCount` travels to `records.reserveCapacity(count)` in
        // LogArchiveReader, so a header claiming 4 billion records kills the process with an
        // OutOfMemoryError — an error, not a `LogFormatError`, which means the archive reader
        // cannot classify the file at all. Every record encodes to at least
        // `4 + fixedLength` bytes, so the plaintext length bounds the count.
        // Android (FrameCodec.decode) has had exactly this guard since the same class of bug.
        let minEncodedBytes = 4 + LogRecordCodec.fixedLength
        guard recordCount <= plaintextLength / minEncodedBytes else {
            throw LogFormatError.corruptRecord
        }
        return LogFrameHeader(
            flags: flags,
            frameIndex: frameIndex,
            firstRecordSeq: firstRecordSeq,
            recordCount: recordCount,
            plaintextLength: plaintextLength,
            payloadLength: payloadLength
        )
    }

    /// Compresses (optionally) + seals + prefixes the header, returning the whole frame.
    ///
    /// `payloadLen` is known before encryption (`compressed.count + 16`), so the header written
    /// into the AAD is already final — the header is never rewritten after authentication.
    static func seal(
        contentKey: SymmetricKey,
        nonceSalt: Data,
        frameIndex: UInt64,
        firstRecordSeq: Int64,
        recordCount: Int,
        plaintext: Data,
        compress: Bool,
        flushInduced: Bool
    ) throws -> Data {
        var payload = plaintext
        var flags: UInt8 = 0
        if compress {
            if let deflated = try? LogCompression.compress(plaintext), deflated.count < plaintext.count {
                payload = deflated
                flags |= LogFormat.frameFlagDeflated
            }
        }
        if flushInduced { flags |= LogFormat.frameFlagFlushInduced }

        let header = LogFrameHeader(
            flags: flags,
            frameIndex: frameIndex,
            firstRecordSeq: firstRecordSeq,
            recordCount: recordCount,
            plaintextLength: plaintext.count,
            payloadLength: payload.count + LogFormat.tagLength
        )
        let headerBytes = encodeHeader(header)
        let aad = headerBytes.prefix(36)
        let sealed = try LogCrypto.seal(
            payload,
            using: contentKey,
            nonce: try LogCrypto.frameNonce(salt: nonceSalt, frameIndex: frameIndex),
            authenticating: Data(aad)
        )
        return headerBytes + sealed
    }

    /// Authenticates/decrypts and (if flagged) inflates one frame.
    static func open(
        contentKey: SymmetricKey,
        nonceSalt: Data,
        header: LogFrameHeader,
        data: Data,
        headerOffset: Int
    ) throws -> Data {
        let payloadStart = headerOffset + LogFormat.frameHeaderLength
        guard payloadStart + header.payloadLength <= data.count else { throw LogFormatError.truncated }
        let sealed = data[data.startIndex + payloadStart ..< data.startIndex + payloadStart + header.payloadLength]
        let aadStart = data.startIndex + headerOffset
        let aad = data[aadStart ..< aadStart + 36]
        let opened = try LogCrypto.open(
            Data(sealed),
            using: contentKey,
            nonce: try LogCrypto.frameNonce(salt: nonceSalt, frameIndex: header.frameIndex),
            authenticating: Data(aad)
        )
        guard header.isDeflated else {
            guard opened.count == header.plaintextLength else { throw LogFormatError.truncated }
            return opened
        }
        guard header.plaintextLength <= LogFormat.maxPlaintextBytes else { throw LogFormatError.truncated }
        let inflated = try LogCompression.decompress(opened)
        guard inflated.count == header.plaintextLength else { throw LogFormatError.truncated }
        return inflated
    }
}
