import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

/// Password-based key derivation for the container (and nothing else).
///
/// Why this exists at all: the container's key used to come from a **single** `HKDF<SHA256>`
/// expansion of the raw passphrase. HKDF is two HMACs — a deterministic, cheap function — so it
/// gives an offline dictionary attack the same cost as one SHA-256 per guess. It is not a password
/// hash and was never meant to be one. Android's `SBK1` has used PBKDF2-HMAC-SHA256 (120k rounds)
/// for exactly this step since day one; the iOS side now does the same thing with a current
/// iteration count, and the container's version byte records which derivation was used.
///
/// Deliberate choices:
/// - **PBKDF2-HMAC-SHA256, not Argon2/scrypt.** Zero-dependency rule: this module may not pull in a
///   crypto package, and CryptoKit ships no password hash at all. PBKDF2 is implementable in ~30
///   lines on top of `HMAC<SHA256>`, is what RFC 8018 standardises, and is what Android already
///   writes — so the two platforms can eventually share a derivation.
/// - **The iteration count is a parameter, stored in the container header** (v2). A reader that
///   guesses a count silently derives a different key, so the count has to travel with the file.
///   Values outside `BackupContainer.acceptedPBKDF2Iterations` are refused *before* the loop runs:
///   the header is unauthenticated, and `2^31` in that field would otherwise hang the process.
/// - **No `CommonCrypto`.** `CCKeyDerivationPBKDF` would be faster, but the rest of this module is
///   written so it compiles on any host with CryptoKit, and a hand-rolled PBKDF2 that is pinned by
///   the RFC 7914 test vector is easier to audit than a module-map import.
///
/// ⚠️ Not to be confused with `PasswordPassphraseDerivation`, which is a plain iterated
/// SHA-256 chain used *before* the container is reached (host side: password → passphrase bytes).
/// That one is still a hash chain on purpose — changing it would change the passphrase bytes every
/// existing container was sealed with.
enum BackupKeyDerivation {
    /// PBKDF2-HMAC-SHA256 (RFC 8018 §5.2). Returns `nil` when CryptoKit is unavailable — callers
    /// must then refuse to seal/unseal rather than silently falling back to something weaker.
    ///
    /// - Parameter keyByteCount: length of the derived key in bytes. Any positive value is allowed
    ///   (the container always asks for 32); blocks are concatenated per the spec.
    static func pbkdf2HMACSHA256(
        password: Data,
        salt: Data,
        iterations: Int,
        keyByteCount: Int
    ) -> Data? {
        #if canImport(CryptoKit)
        guard iterations > 0, keyByteCount > 0 else { return nil }
        let key = SymmetricKey(data: password)
        let hashLength = 32
        let blockCount = (keyByteCount + hashLength - 1) / hashLength
        var derived = Data(capacity: blockCount * hashLength)
        for block in 1...blockCount {
            var input = salt
            input.append(contentsOf: withUnsafeBytes(of: UInt32(block).bigEndian) { Array($0) })
            var u = Data(HMAC<SHA256>.authenticationCode(for: input, using: key))
            var accumulator = u
            if iterations > 1 {
                for _ in 1..<iterations {
                    u = Data(HMAC<SHA256>.authenticationCode(for: u, using: key))
                    for index in 0..<accumulator.count {
                        accumulator[index] ^= u[index]
                    }
                }
            }
            derived.append(accumulator)
        }
        return derived.prefix(keyByteCount)
        #else
        return nil
        #endif
    }
}
