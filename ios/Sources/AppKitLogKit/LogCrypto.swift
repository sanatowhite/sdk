import CryptoKit
import Foundation

/// Big-endian byte helpers for the archive format.
///
/// Hand-rolled because the format spec is normative: the Android writer uses
/// `DataOutputStream`'s big-endian primitives, and a decryptor must read exactly the same
/// bytes. `JSONEncoder`/`PropertyListEncoder` would hide the layout and make a future
/// wire-compatible reader impossible.
struct ByteWriter {
    private(set) var data = Data()

    mutating func u8(_ value: UInt8) { data.append(value) }

    mutating func u16(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func u32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }

    mutating func u64(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    mutating func bytes(_ value: Data) { data.append(value) }

    mutating func fixed(_ value: String, count: Int) {
        let utf8 = Array(value.utf8.prefix(count))
        data.append(contentsOf: utf8)
        if utf8.count < count {
            data.append(contentsOf: [UInt8](repeating: 0, count: count - utf8.count))
        }
    }
}

struct ByteReader {
    private let data: Data
    private(set) var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    var remaining: Int { data.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw LogFormatError.truncated }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw LogFormatError.truncated }
        defer { offset += 2 }
        let base = data.startIndex + offset
        return UInt16(data[base]) << 8 | UInt16(data[base + 1])
    }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw LogFormatError.truncated }
        defer { offset += 4 }
        var value: UInt32 = 0
        for index in 0..<4 {
            value = value << 8 | UInt32(data[data.startIndex + offset + index])
        }
        return value
    }

    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw LogFormatError.truncated }
        defer { offset += 8 }
        var value: UInt64 = 0
        for index in 0..<8 {
            value = value << 8 | UInt64(data[data.startIndex + offset + index])
        }
        return value
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw LogFormatError.truncated }
        defer { offset += count }
        let start = data.startIndex + offset
        return data[start..<(start + count)]
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw LogFormatError.truncated }
        offset += count
    }
}

public enum LogFormatError: Error, LocalizedError {
    case truncated
    case badMagic
    case unsupportedVersion(UInt8)
    case unsupportedAlgorithm(id: UInt8, kind: String)
    case keyIDMismatch(expected: UInt32, found: UInt32)
    case invalidRecipientKey
    case decryptionFailed
    case corruptRecord

    public var errorDescription: String? {
        switch self {
        case .truncated: return "Archive is truncated."
        case .badMagic: return "Not an AppKit log archive."
        case let .unsupportedVersion(version): return "Unsupported format version \(version)."
        case let .unsupportedAlgorithm(id, kind): return "Unsupported \(kind) id \(id)."
        case let .keyIDMismatch(expected, found):
            return "Wrong private key: archive was wrapped for key \(found), not \(expected)."
        case .invalidRecipientKey: return "Recipient public key is not a valid P-256 SPKI."
        case .decryptionFailed: return "Archive could not be decrypted."
        case .corruptRecord: return "Archive contains a corrupt record."
        }
    }
}

/// The archive's normative constants.
///
/// ⚠️ **Not wire-compatible with Android's `:logkit`.** The Android format is `LKF1` with
/// ECIES-P256 over a *raw deflate* frame pipeline and its own HKDF; this is `LKFI` with
/// CryptoKit's AES-GCM and zlib per frame. Sharing a format is a TODO (it needs a shared
/// golden-vector test suite across the two toolchains, plus an iOS decrypt CLI); until then a
/// reader for one platform must never be pointed at the other's files, and both magic strings
/// differ precisely so that mistake fails loudly instead of decrypting garbage.
enum LogFormat {
    static let magic: [UInt8] = Array("LKFI".utf8)
    static let formatVersion: UInt8 = 1
    static let kemID: UInt8 = 1 // ECIES P-256 + HKDF-SHA256
    static let aeadID: UInt8 = 1 // AES-256-GCM, 12-byte nonce, 16-byte tag
    static let compressionID: UInt8 = 1 // zlib (raw deflate per frame)

    /// 4 magic + 1 version + 1 kem + 1 aead + 1 compression + 4 headerLength + 4 keyID
    /// + 12 wrap nonce + 48 wrapped key + 65 ephemeral public key + 4 metadataLength.
    static let fixedHeaderLength = 4 + 1 + 1 + 1 + 1 + 4 + 4 + 12 + 48 + 65 + 4
    static let headerAlignment = 16
    static let wrapNonceLength = 12
    static let contentKeyLength = 32
    static let tagLength = 16
    static let ephemeralKeyLength = 65

    static let hkdfInfo = Data("AppKitLogKit/v1/key-wrap".utf8)

    /// Frame flags.
    static let flagCompressed: UInt8 = 0x01
}

/// ECIES-P256 key wrapping — the piece that makes "private key offline" actually true.
///
/// Why ECIES and not RSA-OAEP: the Android module's ADR-length reasoning applies verbatim, and
/// on Apple's side `CryptoKit` makes the choice strictly better — a P-256 ECDH + HKDF agreement
/// has a single, versioned derivation path, whereas `SecKeyCreateEncryptedData`'s OAEP digest
/// parameter has the same "which digest did the platform actually use" ambiguity Android's JCE
/// had. Losing that ambiguity is worth the ~40 lines here.
enum LogCrypto {
    /// Derives the key-wrapping key: ECDH(ephemeral private, recipient public) →
    /// HKDF-SHA256(salt = wrap nonce, info = fixed label) → 32 bytes.
    static func wrapKey(
        sharedSecret: SharedSecret,
        salt: Data
    ) -> SymmetricKey {
        sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: LogFormat.hkdfInfo,
            outputByteCount: LogFormat.contentKeyLength
        )
    }

    static func recipientPublicKey(fromBase64 spkiDer: String) throws -> P256.KeyAgreement.PublicKey {
        guard let der = Data(base64Encoded: spkiDer) else { throw LogFormatError.invalidRecipientKey }
        do {
            return try P256.KeyAgreement.PublicKey(derRepresentation: der)
        } catch {
            throw LogFormatError.invalidRecipientKey
        }
    }

    /// Builds a 12-byte AES-GCM nonce: 4-byte file prefix + 8-byte big-endian counter.
    ///
    /// Deterministic on purpose — the counter is stored implicitly (a reader knows the frame
    /// index), so each frame costs no nonce bytes on disk. Safe because the content key is
    /// fresh per file; the prefix only guards against a key being reused by a buggy rotation.
    static func nonce(prefix: Data, counter: UInt64) -> AES.GCM.Nonce {
        var writer = ByteWriter()
        writer.bytes(prefix.prefix(4))
        writer.u64(counter)
        // `AES.GCM.Nonce(data:)` only fails for an invalid length, and this is always 12.
        return try! AES.GCM.Nonce(data: writer.data)
    }

    static func seal(_ plaintext: Data, using key: SymmetricKey, nonce: AES.GCM.Nonce) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, using key: SymmetricKey, nonce: AES.GCM.Nonce) throws -> Data {
        guard sealed.count >= LogFormat.tagLength else { throw LogFormatError.truncated }
        let ciphertext = sealed.prefix(sealed.count - LogFormat.tagLength)
        let tag = sealed.suffix(LogFormat.tagLength)
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw LogFormatError.decryptionFailed
        }
    }

    static func sha256Prefix4(_ data: Data) -> UInt32 {
        let digest = SHA256.hash(data: data)
        return digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }
}

/// zlib helpers — the "compression" half of "compressed and encrypted".
enum LogCompression {
    static func compress(_ data: Data) throws -> Data {
        try (data as NSData).compressed(using: .zlib) as Data
    }

    static func decompress(_ data: Data) throws -> Data {
        try (data as NSData).decompressed(using: .zlib) as Data
    }
}

/// Conversions a keygen script and tests need.
public enum LogKeyPair {
    /// A fresh P-256 key agreement pair, plus the values `LogKitConfig` takes.
    public struct Generated {
        public let privateKey: P256.KeyAgreement.PrivateKey
        public let publicKeyBase64SPKI: String
        public let keyID: UInt32
    }

    public static func generate() -> Generated {
        let privateKey = P256.KeyAgreement.PrivateKey()
        let der = privateKey.publicKey.derRepresentation
        return Generated(
            privateKey: privateKey,
            publicKeyBase64SPKI: der.base64EncodedString(),
            keyID: LogCrypto.sha256Prefix4(der)
        )
    }

    /// Parses a base64 SPKI DER public key (what `BuiltInRecipientKey` stores).
    public static func publicKey(fromBase64SPKI base64: String) throws -> P256.KeyAgreement.PublicKey {
        try LogCrypto.recipientPublicKey(fromBase64: base64)
    }
}
