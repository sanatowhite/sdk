import CryptoKit
import Foundation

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
        case .badMagic: return "Not a logkit archive."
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

/// The archive's normative constants — **byte-identical to Android `:logkit`'s `LKF1`.**
///
/// This is a shared on-disk format, not a lookalike: a file written on iOS must decrypt on
/// Android and vice versa. Every value here has a counterpart in
/// `logkit/android/src/main/java/io/sanato/logkit/format/` (`FileHeaderCodec` / `FrameCodec` /
/// `RecordCodec` / `Envelope`), and `logkit/README.md`'s "归档格式" section is the spec.
///
/// Changing anything in this file without regenerating **both** golden fixtures under
/// `logkit/fixtures/` silently breaks the other platform. That is what
/// `logkit/android/src/test/.../GoldenVectors.kt` and `LogFormatGoldenVectorTests` exist to catch.
enum LogFormat {
    static let magic: [UInt8] = Array("LKF1".utf8)
    static let frameMagic: [UInt8] = Array("LKFR".utf8)

    static let formatVersion: UInt8 = 1
    static let kemIDECIESP256: UInt8 = 1
    static let aeadIDAES256GCM: UInt8 = 1
    static let compressionIDRawDeflate: UInt8 = 1

    /// 4 magic + 1 version + 1 kem + 1 aead + 1 compression + 4 headerLength + 4 keyId
    /// + 4 nonceSalt + 8 createdAtWallMillis + 8 createdAtElapsedNanos + 8 fileSeq + 4 pid
    /// + 2 processTagLen + 2 wrappedKeyLen + 2 metadataLen + 2 reserved0
    /// + 4 headerCrc32 + 4 reserved1.
    static let fixedHeaderLength = 64
    static let headerAlignment = 16
    /// Where `headerCrc32` lives; also the end of the CRC's first covered run.
    static let headerCrcOffset = 56
    /// `reserved1` sits between the CRC and the tail; the second covered run starts here.
    static let headerCrcResumeOffset = 64

    static let nonceSaltLength = 4
    static let keyWrapNonceLength = 12
    static let contentKeyLength = 32
    static let tagLength = 16
    static let ephemeralPointLength = 65
    /// ephPoint(65) ‖ kwNonce(12) ‖ ciphertext‖tag(48).
    static let wrappedKeyLength = ephemeralPointLength + keyWrapNonceLength + contentKeyLength + tagLength

    static let frameHeaderLength = 40
    /// `frameFlags` bit 0: the payload was deflated before it was sealed.
    static let frameFlagDeflated: UInt8 = 0x01
    /// `frameFlags` bit 1: this frame was pushed out by a flush barrier, not by the linger timer.
    static let frameFlagFlushInduced: UInt8 = 0x02

    /// Hard bound on one frame's plaintext. A decryptor sees this length *before* authenticating
    /// anything, so it is an attack-surface limit, not a tuning knob.
    static let maxPlaintextBytes = 4 * 1024 * 1024

    /// HKDF parameters for the key-wrap KEK — ASCII, and part of the wire format.
    /// `info = prefix ‖ 0x00 ‖ keyId(4) ‖ fileSeq(8)`.
    static let hkdfSalt = Data("logkit/v1/salt".utf8)
    static let hkdfInfoPrefix = Data("logkit/v1/filekey".utf8)

    static let maxTagBytes = 255
    static let maxThreadNameBytes = 65_535
}

/// The injectable randomness seam.
///
/// Production uses the system generator. Tests (and the golden-vector writer) pass a fixed
/// sequence so the resulting file is byte-reproducible — otherwise "the committed fixture still
/// matches what this writer produces" would be unassertable.
struct LogRandom: Sendable {
    /// `@Sendable` (not just `Sendable`) because the value is stored in `LogStore` (a
    /// `@unchecked Sendable` class) and read on the writer queue: the closure itself is what
    /// crosses, so *it* has to be safe to call from any thread. `let`, not `var` — nothing in the
    /// pipeline ever re-assigns it, so immutability makes the `Sendable` claim structural.
    let bytes: @Sendable (Int) -> Data

    static let system = LogRandom { count in
        var generator = SystemRandomNumberGenerator()
        return Data((0..<max(0, count)).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }
}

/// ECIES-P256 key wrapping — the piece that makes "private key offline" actually true.
///
/// Mirrors `logkit/.../format/Envelope.kt` parameter for parameter:
///
/// ```
/// eph  = one-shot EC(secp256r1) key pair
/// z    = ECDH(ephPrivate, recipientPublic)                     32-byte shared secret
/// kek  = HKDF-SHA256(salt="logkit/v1/salt", ikm=z,
///                    info="logkit/v1/filekey"‖0x00‖keyId‖fileSeq, L=32)
/// blob = ephPubPoint(65) ‖ kwNonce(12) ‖ AES-256-GCM(kek, kwNonce, aad).seal(contentKey)
/// aad  = ephPubPoint ‖ keyId(4) ‖ fileSeq(8)
/// ```
///
/// Why ECIES and not RSA-OAEP: Android's JCE providers historically ignored the requested OAEP
/// MGF1 digest and defaulted to SHA-1 while desktop JVMs used SHA-256 — files encrypted on a
/// device were then *permanently* undecryptable on a developer machine, discovered weeks later.
/// ECIES pins the curve, KDF and AEAD by the bytes above, so there is no such ambiguity. On
/// Apple's side `CryptoKit` makes the choice strictly better as well: one versioned derivation
/// path instead of `SecKeyCreateEncryptedData`'s OAEP-digest parameter.
enum LogCrypto {
    static func keyID(for publicKey: P256.KeyAgreement.PublicKey) -> UInt32 {
        sha256Prefix4(publicKey.derRepresentation)
    }

    static func sha256Prefix4(_ data: Data) -> UInt32 {
        let digest = SHA256.hash(data: data)
        return digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    static func recipientPublicKey(fromBase64 spkiDer: String) throws -> P256.KeyAgreement.PublicKey {
        guard let der = Data(base64Encoded: spkiDer) else { throw LogFormatError.invalidRecipientKey }
        do {
            return try P256.KeyAgreement.PublicKey(derRepresentation: der)
        } catch {
            throw LogFormatError.invalidRecipientKey
        }
    }

    /// `kek = HKDF-SHA256(salt, ikm=ECDH secret, info=prefix‖0x00‖keyId‖fileSeq, L=32)`.
    static func wrapKey(
        sharedSecret: SharedSecret,
        keyID: UInt32,
        fileSeq: Int64
    ) -> SymmetricKey {
        var info = LogFormat.hkdfInfoPrefix
        info.append(0)
        info.append(BigEndian.bytes(keyID))
        info.append(BigEndian.bytes(fileSeq))
        return sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: LogFormat.hkdfSalt,
            sharedInfo: info,
            outputByteCount: LogFormat.contentKeyLength
        )
    }

    /// Wraps `contentKey` for `recipient` and returns the 125-byte `wrappedKey` blob.
    ///
    /// `fileSeq` is folded into both the HKDF `info` and the AAD, so one file's `wrappedKey`
    /// cannot be spliced onto another file's header.
    static func wrap(
        recipient: P256.KeyAgreement.PublicKey,
        contentKey: Data,
        keyID: UInt32,
        fileSeq: Int64,
        random: LogRandom
    ) throws -> Data {
        precondition(contentKey.count == LogFormat.contentKeyLength, "content key must be 32 bytes")
        let ephemeral = makeEphemeralPrivateKey(random: random)
        let ephemeralPoint = ephemeral.publicKey.x963Representation
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
        let kek = wrapKey(sharedSecret: shared, keyID: keyID, fileSeq: fileSeq)
        let kwNonce = try nonceData(random: random, length: LogFormat.keyWrapNonceLength)
        let aad = ephemeralPoint + BigEndian.bytes(keyID) + BigEndian.bytes(fileSeq)

        let sealed = try AES.GCM.seal(
            contentKey,
            using: kek,
            nonce: try AES.GCM.Nonce(data: kwNonce),
            authenticating: aad
        )
        return ephemeralPoint + kwNonce + sealed.ciphertext + sealed.tag
    }

    /// The inverse. A wrong key, a tampered blob or a mismatched AAD all throw
    /// `LogFormatError.decryptionFailed`.
    static func unwrap(
        recipientPrivateKey: P256.KeyAgreement.PrivateKey,
        wrappedKey: Data,
        keyID: UInt32,
        fileSeq: Int64
    ) throws -> Data {
        guard wrappedKey.count == LogFormat.wrappedKeyLength else { throw LogFormatError.decryptionFailed }
        let ephemeralPoint = wrappedKey.prefix(LogFormat.ephemeralPointLength)
        let kwNonce = wrappedKey.prefix(LogFormat.ephemeralPointLength + LogFormat.keyWrapNonceLength)
            .suffix(LogFormat.keyWrapNonceLength)
        let sealed = wrappedKey.suffix(LogFormat.contentKeyLength + LogFormat.tagLength)

        let ephemeral: P256.KeyAgreement.PublicKey
        do {
            ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: ephemeralPoint)
        } catch {
            throw LogFormatError.invalidRecipientKey
        }
        let shared = try recipientPrivateKey.sharedSecretFromKeyAgreement(with: ephemeral)
        let kek = wrapKey(sharedSecret: shared, keyID: keyID, fileSeq: fileSeq)
        let aad = Data(ephemeralPoint) + BigEndian.bytes(keyID) + BigEndian.bytes(fileSeq)
        let ciphertext = sealed.prefix(LogFormat.contentKeyLength)
        let tag = sealed.suffix(LogFormat.tagLength)
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: kwNonce),
                ciphertext: ciphertext,
                tag: tag
            )
            return try AES.GCM.open(box, using: kek, authenticating: aad)
        } catch {
            throw LogFormatError.decryptionFailed
        }
    }

    /// A fresh per-file AES-256-GCM content key.
    static func generateContentKey(random: LogRandom) -> Data {
        (try? nonceData(random: random, length: LogFormat.contentKeyLength)) ?? Data()
    }

    /// `nonce = nonceSalt(4) ‖ frameIndex(8)` — all 12 bytes on the wire are zero, because a
    /// reader derives the index from the frame's position/header. Safe because the content key is
    /// fresh per file and `frameIndex` strictly increases within one file (the writer never
    /// appends to an existing file — see `LogStore`).
    static func frameNonce(salt: Data, frameIndex: UInt64) throws -> AES.GCM.Nonce {
        var writer = ByteWriter()
        writer.bytes(salt.prefix(LogFormat.nonceSaltLength))
        writer.u64(frameIndex)
        return try AES.GCM.Nonce(data: writer.data)
    }

    /// `sealed = ciphertext ‖ tag`, the layout the frame payload uses.
    static func seal(
        _ plaintext: Data,
        using key: SymmetricKey,
        nonce: AES.GCM.Nonce,
        authenticating aad: Data
    ) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        return box.ciphertext + box.tag
    }

    static func open(
        _ sealed: Data,
        using key: SymmetricKey,
        nonce: AES.GCM.Nonce,
        authenticating aad: Data
    ) throws -> Data {
        guard sealed.count >= LogFormat.tagLength else { throw LogFormatError.truncated }
        let ciphertext = sealed.prefix(sealed.count - LogFormat.tagLength)
        let tag = sealed.suffix(LogFormat.tagLength)
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw LogFormatError.decryptionFailed
        }
    }

    /// A random ephemeral key, *or* a deterministic one when the caller supplied a fixed random
    /// source. `rawRepresentation` validates the scalar, so an unlucky fixed sample falls back to
    /// a system key rather than failing the whole file.
    private static func makeEphemeralPrivateKey(random: LogRandom) -> P256.KeyAgreement.PrivateKey {
        let raw = random.bytes(32)
        if raw.count == 32, let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: raw) {
            return key
        }
        return P256.KeyAgreement.PrivateKey()
    }

    private static func nonceData(random: LogRandom, length: Int) throws -> Data {
        let data = random.bytes(length)
        guard data.count == length else { throw LogFormatError.decryptionFailed }
        return data
    }
}

/// Raw-deflate helpers — the "compressed" half of "compressed and encrypted".
///
/// `NSData.CompressionAlgorithm.zlib` is a *raw* DEFLATE stream (RFC 1951), with no zlib header
/// and no Adler-32 trailer, which is exactly what Android's `Deflater(DEFAULT_COMPRESSION, true)`
/// produces. A zlib-wrapped stream here would make every frame unreadable on the other platform.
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
