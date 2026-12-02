import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

public enum BackupFormatError: Error, LocalizedError {
    case badMagic
    case unsupportedVersion(Int)
    case wrongPassphrase
    case corruptPayload
    /// The container's stored PBKDF2 iteration count is outside the accepted range.
    ///
    /// The count lives in the header, i.e. **before** anything is authenticated, so it is caller-
    /// controlled: `2_000_000_000` would spin PBKDF2 for hours (an ANR in the app), and `10` would
    /// hand back a key with no stretching at all. Anything outside
    /// `BackupContainer.acceptedPBKDF2Iterations` is refused before a single round runs.
    case invalidKDFIterations(Int)

    public var errorDescription: String? {
        switch self {
        case .badMagic: return "Not an AppKit backup container."
        case let .unsupportedVersion(version): return "Unsupported container version \(version)."
        case .wrongPassphrase: return "Wrong passphrase."
        case .corruptPayload: return "Backup payload is corrupt."
        case let .invalidKDFIterations(iterations):
            return "Container asks for \(iterations) PBKDF2 iterations, outside the accepted range."
        }
    }
}

/// The self-describing encrypted container.
///
/// Reads on Android are format-detected by magic (`SBK1` vs the three legacy formats). This iOS
/// side writes **`SBKI`** — deliberately a different magic — because it is not wire-compatible
/// with the Android container: different KDF (HKDF-SHA256 vs the Android key schedule) and a
/// different payload encoding. Two different magic strings mean a cross-platform mistake fails
/// loudly with `.badMagic` instead of silently decrypting to garbage. Making the two formats
/// interchangeable is a TODO, and it needs a shared golden-vector suite before it can be called
/// done — see `docs/ios-architecture.md`.
///
/// Layout (v2 — what [`seal`] writes):
/// ```
/// 0   4  magic "SBKI"
/// 4   1  formatVersion (2)
/// 5  16  kdf salt
/// 21  4  PBKDF2 iteration count (big-endian UInt32)
/// 25 12  AES-GCM nonce
/// 37  …  ciphertext || 16-byte tag
/// ```
///
/// v1 (read-only, still opened) has no iteration count and derives the key with a bare
/// `HKDF<SHA256>` expansion — see `deriveKeyV1`:
/// ```
/// 0   4  magic "SBKI"
/// 4   1  formatVersion (1)
/// 5  16  kdf salt
/// 21 12  AES-GCM nonce
/// 33  …  ciphertext || 16-byte tag
/// ```
public enum BackupContainer {
    public static let magic: [UInt8] = Array("SBKI".utf8)
    /// Version written by [`seal`]. v2 = PBKDF2-stretched key derivation.
    public static let formatVersion: Int = 2
    /// Versions [`unseal`] still opens. Bumping [`formatVersion`] must never drop an old one:
    /// users' cloud folders are full of containers written by the version we shipped before.
    public static let readableFormatVersions: ClosedRange<Int> = 1...2
    /// The `manifestVersion` written into the payload header. Deliberately **not** tied to
    /// [`formatVersion`] any more: the container envelope (v2) and the payload JSON shape (v1) are
    /// two independent contracts, and a host that reads `ManifestHeader.manifestVersion` must not
    /// see it drift because the KDF changed.
    public static let payloadManifestVersion: Int = 1

    static let saltLength = 16
    static let nonceLength = 12
    static let iterationsByteCount = 4
    /// OWASP's current floor for PBKDF2-HMAC-SHA256.
    static let defaultPBKDF2Iterations = 210_000
    /// Accepted range for a *stored* iteration count. Below the floor = no real stretching; above
    /// the ceiling = a header field can make the app spin for hours.
    static let acceptedPBKDF2Iterations = 100_000...1_000_000

    struct Payload: Codable {
        let header: ManifestHeader
        let records: [BackupRecord]
    }

    /// Serializes and encrypts.
    ///
    /// - Parameter passphrase: raw bytes from the host. The derived key is never returned or
    ///   cached; only the sealed container leaves this call.
    public static func seal(
        header: ManifestHeader,
        records: [BackupRecord],
        passphrase: Data
    ) throws -> Data {
        try seal(
            header: header,
            records: records,
            passphrase: passphrase,
            pbkdf2Iterations: defaultPBKDF2Iterations
        )
    }

    static func seal(
        header: ManifestHeader,
        records: [BackupRecord],
        passphrase: Data,
        pbkdf2Iterations: Int
    ) throws -> Data {
        // Writing a container our own reader would refuse is the worst of both worlds (a "backup"
        // that cannot be restored), so the writer is strict about the same range the reader is.
        guard acceptedPBKDF2Iterations.contains(pbkdf2Iterations) else {
            throw BackupFormatError.invalidKDFIterations(pbkdf2Iterations)
        }
        let payload = try JSONEncoder().encode(Payload(header: header, records: records))
        let salt = Data((0..<saltLength).map { _ in UInt8.random(in: 0...255) })
        let nonceData = Data((0..<nonceLength).map { _ in UInt8.random(in: 0...255) })

        var output = Data(magic)
        output.append(UInt8(formatVersion))
        output.append(salt)
        output.append(contentsOf: withUnsafeBytes(of: UInt32(pbkdf2Iterations).bigEndian) { Array($0) })
        output.append(nonceData)

        #if canImport(CryptoKit)
        let key = try deriveKeyV2(passphrase: passphrase, salt: salt, iterations: pbkdf2Iterations)
        let box = try AES.GCM.seal(payload, using: key, nonce: try AES.GCM.Nonce(data: nonceData))
        output.append(box.ciphertext)
        output.append(box.tag)
        #else
        // No crypto available: refuse rather than write a plaintext "encrypted" backup.
        throw BackupFormatError.corruptPayload
        #endif
        return output
    }

    /// Verifies and decrypts.
    public static func unseal(
        _ data: Data,
        passphrase: Data
    ) throws -> (header: ManifestHeader, records: [BackupRecord]) {
        guard data.count > magic.count else { throw BackupFormatError.corruptPayload }
        guard Array(data.prefix(magic.count)) == magic else { throw BackupFormatError.badMagic }
        var reader = BackupByteReader(data)
        let _ = try reader.bytes(magic.count)
        let version = Int(try reader.u8())
        guard readableFormatVersions.contains(version) else {
            throw BackupFormatError.unsupportedVersion(version)
        }
        let salt = try reader.bytes(saltLength)
        // v2 stores its iteration count; the value is **unauthenticated** (it is in the header, and
        // the MAC covers the header only after the key exists), so validate before using it.
        var iterations: Int?
        if version >= 2 {
            let raw = try reader.bytes(iterationsByteCount)
            let stored = raw.reduce(0) { ($0 << 8) | Int($1) }
            guard acceptedPBKDF2Iterations.contains(stored) else {
                throw BackupFormatError.invalidKDFIterations(stored)
            }
            iterations = stored
        }
        let nonceData = try reader.bytes(nonceLength)
        let sealed = try reader.bytes(reader.remaining)

        #if canImport(CryptoKit)
        let key: SymmetricKey
        if let iterations {
            key = try deriveKeyV2(passphrase: passphrase, salt: salt, iterations: iterations)
        } else {
            key = deriveKeyV1(passphrase: passphrase, salt: salt)
        }
        guard sealed.count > 16 else { throw BackupFormatError.corruptPayload }
        let ciphertext = sealed.prefix(sealed.count - 16)
        let tag = sealed.suffix(16)
        let payloadData: Data
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: nonceData),
                ciphertext: ciphertext,
                tag: tag
            )
            payloadData = try AES.GCM.open(box, using: key)
        } catch {
            // A GCM tag mismatch is either a wrong passphrase or a corrupted file, and the two
            // are indistinguishable by design. Report the actionable one.
            throw BackupFormatError.wrongPassphrase
        }
        #else
        throw BackupFormatError.corruptPayload
        #endif

        guard let payload = try? JSONDecoder().decode(Payload.self, from: payloadData) else {
            throw BackupFormatError.corruptPayload
        }
        return (payload.header, payload.records)
    }

    #if canImport(CryptoKit)
    /// v2: stretch first, then expand.
    ///
    /// `PBKDF2-HMAC-SHA256` is the part that actually costs an attacker something per guess (210k
    /// HMACs). The `HKDF` step after it is **not** stretching — it only keeps one derived secret
    /// from being used directly as an AES key and pins the `info` label as domain separation, which
    /// is why the v2 label differs from v1's.
    static func deriveKeyV2(passphrase: Data, salt: Data, iterations: Int) throws -> SymmetricKey {
        guard let stretched = BackupKeyDerivation.pbkdf2HMACSHA256(
            password: passphrase,
            salt: salt,
            iterations: iterations,
            keyByteCount: 32
        ) else {
            // Only reachable without usable crypto (or a nonsensical count, which `seal`/`unseal`
            // already reject). Never fall back to deriving from empty key material.
            throw BackupFormatError.corruptPayload
        }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: stretched),
            salt: salt,
            info: Data("AppKitBackupKit/sbki/v2".utf8),
            outputByteCount: 32
        )
    }

    /// v1: read-only. This is the old schedule — a **single** HKDF expansion of the raw passphrase,
    /// i.e. no stretching at all (HKDF is two HMACs). Kept byte-identical so containers already in
    /// users' cloud folders keep opening; do not "improve" it.
    static func deriveKeyV1(passphrase: Data, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: passphrase),
            salt: salt,
            info: Data("AppKitBackupKit/sbki/v1".utf8),
            outputByteCount: 32
        )
    }
    #endif
}

/// Tiny big-endian reader, local to this module (zero-dependency rule: no shared helper target).
struct BackupByteReader {
    private let data: Data
    private(set) var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = 0
    }

    var remaining: Int { data.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw BackupFormatError.corruptPayload }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw BackupFormatError.corruptPayload }
        defer { offset += count }
        let start = data.startIndex + offset
        return data[start..<(start + count)]
    }
}
