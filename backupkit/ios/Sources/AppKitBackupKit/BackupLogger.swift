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

/// Genuinely `Sendable`: it has no stored properties at all, so "shared mutable state" cannot
/// exist. That is what lets `NoBackupLogger.shared` be a `static let` global.
public final class NoBackupLogger: BackupLogger, Sendable {
    public static let shared = NoBackupLogger()
    public init() {}
    public func info(_ message: String) {}
    public func warn(_ message: String, error: (any Error)?) {}
}

/// Collects messages in memory for tests.
///
/// `@unchecked Sendable` because the only mutable state is `messages`, and every read/write of it
/// (both `info`/`warn` and the `recorded` snapshot) is inside `lock`. There is no code path that
/// touches the array outside that critical section.
public final class RecordingBackupLogger: BackupLogger, @unchecked Sendable {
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

/// `Sendable`: the only stored property is an immutable `Data`. That matters because
/// `passphrase()` is `async` — the provider is handed to a task and its result crosses back.
public final class StaticPassphraseProvider: PassphraseProvider, Sendable {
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
/// and a published SDK should not leave it to the reader.
///
/// ⚠️ **This is not PBKDF2.** It is an iterated `SHA-256(password ‖ salt)` chain, which
/// CryptoKit can do without CommonCrypto. That means: (a) it is **not** byte-compatible with
/// Android's PBKDF2 derivation, and (b) it does not have PBKDF2's memory-hardness tuning — its
/// cost is purely the iteration count. Both are consequences of the zero-dependency rule (this
/// module's crypto cannot pull in a real KDF), and both are why the container format is versioned:
/// if the container is ever aligned with Android's `SBK1`, this type has to become PBKDF2 at the
/// same time. Do not describe it as PBKDF2 anywhere else, and do not reuse it for anything whose
/// security claim depends on PBKDF2's properties.
/// Deliberately not Argon2 either, for the same dependency reason.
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
