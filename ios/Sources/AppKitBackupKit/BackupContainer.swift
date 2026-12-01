import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

public enum BackupFormatError: Error, LocalizedError {
    case badMagic
    case unsupportedVersion(Int)
    case wrongPassphrase
    case corruptPayload

    public var errorDescription: String? {
        switch self {
        case .badMagic: return "Not an AppKit backup container."
        case let .unsupportedVersion(version): return "Unsupported container version \(version)."
        case .wrongPassphrase: return "Wrong passphrase."
        case .corruptPayload: return "Backup payload is corrupt."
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
/// done — see `ios/README.md`.
///
/// Layout:
/// ```
/// 0   4  magic "SBKI"
/// 4   1  formatVersion (1)
/// 5  16  kdf salt
/// 21 12  AES-GCM nonce
/// 33  …  ciphertext || 16-byte tag
/// ```
public enum BackupContainer {
    public static let magic: [UInt8] = Array("SBKI".utf8)
    public static let formatVersion: Int = 1
    static let saltLength = 16
    static let nonceLength = 12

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
        let payload = try JSONEncoder().encode(Payload(header: header, records: records))
        let salt = Data((0..<saltLength).map { _ in UInt8.random(in: 0...255) })
        let nonceData = Data((0..<nonceLength).map { _ in UInt8.random(in: 0...255) })

        var output = Data(magic)
        output.append(UInt8(formatVersion))
        output.append(salt)
        output.append(nonceData)

        #if canImport(CryptoKit)
        let key = deriveKey(passphrase: passphrase, salt: salt)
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
        let fixed = magic.count + 1 + saltLength + nonceLength
        guard data.count > fixed else { throw BackupFormatError.corruptPayload }
        guard Array(data.prefix(magic.count)) == magic else { throw BackupFormatError.badMagic }
        var reader = BackupByteReader(data)
        let _ = try reader.bytes(magic.count)
        let version = Int(try reader.u8())
        guard version == formatVersion else { throw BackupFormatError.unsupportedVersion(version) }
        let salt = try reader.bytes(saltLength)
        let nonceData = try reader.bytes(nonceLength)
        let sealed = try reader.bytes(reader.remaining)

        #if canImport(CryptoKit)
        let key = deriveKey(passphrase: passphrase, salt: salt)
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
    static func deriveKey(passphrase: Data, salt: Data) -> SymmetricKey {
        // HKDF, not a raw hash: the passphrase is host-chosen and may have low entropy, so the
        // salt + info label matter for domain separation.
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
