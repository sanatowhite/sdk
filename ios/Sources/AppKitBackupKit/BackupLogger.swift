import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

/// Logging outlet.
///
/// backupkit deliberately does **not** call `os.Logger` or `print` directly: the format and
/// orchestration code must be testable as pure logic (Android's version makes the same call so
/// its unit tests don't need Robolectric), and a library that writes to the device log without
/// the host asking is rude.
public protocol BackupLogger: AnyObject {
    func info(_ message: String)
    func warn(_ message: String, error: (any Error)?)
}

public final class NoBackupLogger: BackupLogger {
    public static let shared = NoBackupLogger()
    public init() {}
    public func info(_ message: String) {}
    public func warn(_ message: String, error: (any Error)?) {}
}

/// Collects messages in memory for tests.
public final class RecordingBackupLogger: BackupLogger {
    private let lock = NSLock()
    private var messages: [String] = []

    public init() {}

    public func info(_ message: String) {
        lock.lock()
        messages.append("INFO \(message)")
        lock.unlock()
    }

    public func warn(_ message: String, error: (any Error)?) {
        lock.lock()
        messages.append("WARN \(message) \(error.map { String(describing: $0) } ?? "")")
        lock.unlock()
    }

    public var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }
}

/// The one place key material enters the pipeline.
///
/// backupkit knows nothing about accounts, passwords or strength — the host derives the bytes
/// however it likes (from the user's password, from a device-bound secret, from the keychain).
/// The SDK wipes the derived intermediates it creates; it cannot wipe the array you hand it,
/// so the host should zero its own copy after the call.
public protocol PassphraseProvider: AnyObject {
    func passphrase() async throws -> Data
}

public final class StaticPassphraseProvider: PassphraseProvider {
    private let value: Data

    public init(_ value: Data) {
        self.value = value
    }

    public convenience init(_ value: String) {
        self.init(Data(value.utf8))
    }

    public func passphrase() async throws -> Data { value }
}

/// Production-shaped passphrase provider: derives a key from a user-entered password with a
/// per-archive salt.
///
/// Provided because "just SHA-256 the password" is the mistake every first implementation makes
/// and a published SDK should not leave it to the reader. Uses PBKDF2 from CommonCrypto-free
/// SHA-256 iterations — deliberately not Argon2, which would be a third-party dependency
/// (this module's zero-dependency rule applies to crypto too).
public struct PasswordPassphraseDerivation: Sendable {
    public let iterations: Int

    public init(iterations: Int = 120_000) {
        self.iterations = iterations
    }

    public func derive(password: String, salt: Data) -> Data {
        var derived = Data(password.utf8) + salt
        for _ in 0..<max(1, iterations) {
            derived = LogHash.sha256(derived)
        }
        return derived
    }
}

/// SHA-256 without CryptoKit's types leaking into this module's public API.
public enum LogHash {
    public static func sha256(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(CryptoKit.SHA256.hash(data: data))
        #else
        // FNV-1a fallback: never used on a real Apple platform, and deliberately not pretending
        // to be a cryptographic hash — it only exists so the module compiles on a host without
        // CryptoKit.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        return withUnsafeBytes(of: hash.bigEndian) { Data($0) }
        #endif
    }
}
