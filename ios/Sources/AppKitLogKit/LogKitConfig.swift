import Foundation

/// Configuration for `LogKit`.
///
/// Android `:logkit` uses a private-init `LogKitConfig` + `Builder` because a Kotlin `data
/// class` would freeze `copy()`/`componentN()` into the ABI. Swift's struct-with-defaults has
/// no `componentN()` and adding a field with a default is source-compatible for callers using
/// the memberwise-free designated initializer below, so a builder would be ceremony with no
/// payoff. Kept immutable in spirit: `LogKit.install` copies the value.
public struct LogKitConfig {
    /// Lines below this level are dropped before they reach the queue.
    public var minLevel: LogLevel
    /// Bounded queue. When it is full the **oldest** record is dropped and counted in
    /// `LogKitStats.droppedRecords` — dropping the newest would lose the crash context that
    /// matters.
    public var queueCapacity: Int
    public var maxFileBytes: Int
    public var totalBudgetBytes: Int
    public var maxFileCount: Int
    /// Records are grouped into frames until this much plaintext accumulates, matching Android's
    /// `maxFrameBytes` default. It is a frame *policy*, not a format limit — the format's own bound
    /// is `LogFormat.maxPlaintextBytes`.
    public var maxFrameBytes: Int
    /// Truncate an over-long message rather than dropping the line.
    public var maxMessageBytes: Int
    /// Mirror every line to `os.Logger` **as well**.
    ///
    /// ⚠️ **Ignored in a release build.** The mirror writes `message` and `tag` to the unified
    /// log with `privacy: .public`, i.e. user text in a system-wide, non-encrypted log — which is
    /// exactly what the rest of this module encrypts. So the switch is a *request*, honoured only
    /// when this package was compiled with `DEBUG` (`LogKit.osLogMirroringCompiledIn`); setting
    /// it to `true` in a release build is not an error, it simply does nothing.
    public var mirrorToOSLog: Bool
    /// Recipient key for the per-file ECIES wrap, as base64 SubjectPublicKeyInfo DER.
    /// Override this for your own dev builds — the built-in key's private half is not in the
    /// repository, so **nobody** (including you) can decrypt a default-configured archive.
    public var recipientPublicKeyBase64: String
    /// SHA-256(DER) truncated to 4 bytes, big-endian. Written into the file header so a
    /// decryptor can distinguish "wrong key" from "corrupt file".
    public var recipientKeyID: UInt32
    /// Free-form key/value written into each file header in the clear (no secrets) so an
    /// archive can be triaged without the private key.
    public var metadata: [String: String]

    public init(
        minLevel: LogLevel = .debug,
        queueCapacity: Int = 4096,
        maxFileBytes: Int = 1 * 1024 * 1024,
        totalBudgetBytes: Int = 5 * 1024 * 1024,
        maxFileCount: Int = 24,
        maxFrameBytes: Int = 32 * 1024,
        maxMessageBytes: Int = 8192,
        mirrorToOSLog: Bool = false,
        recipientPublicKeyBase64: String = BuiltInRecipientKey.publicKeyBase64,
        recipientKeyID: UInt32 = BuiltInRecipientKey.keyID,
        metadata: [String: String] = [:]
    ) {
        self.minLevel = minLevel
        self.queueCapacity = max(1, queueCapacity)
        self.maxFileBytes = max(1024, maxFileBytes)
        self.totalBudgetBytes = max(self.maxFileBytes, totalBudgetBytes)
        self.maxFileCount = max(1, maxFileCount)
        // Clamped to the format's own bound, not just to a sane-looking minimum: a frame whose
        // plaintext exceeds `LogFormat.maxPlaintextBytes` cannot be read back by either platform
        // (the reader treats it as absurd and resyncs past it), so allowing the knob to go past
        // it would let a host configure a writer that produces unreadable archives.
        self.maxFrameBytes = min(max(1024, maxFrameBytes), LogFormat.maxPlaintextBytes)
        self.maxMessageBytes = max(128, maxMessageBytes)
        self.mirrorToOSLog = mirrorToOSLog
        self.recipientPublicKeyBase64 = recipientPublicKeyBase64
        self.recipientKeyID = recipientKeyID
        self.metadata = metadata
    }

    /// Fluent setter, so a call site reads like the Android builder without a separate type.
    public func with(_ mutate: (inout LogKitConfig) -> Void) -> LogKitConfig {
        var copy = self
        mutate(&copy)
        return copy
    }
}

/// The key archives are encrypted to by default.
///
/// ⚠️ **Template key.** The private half was generated once by
/// `swift Tools/logkit-keygen.swift` and deliberately never committed. Replace it before
/// shipping: generating a new pair and pasting the public half here is the iOS equivalent of
/// Android's `scripts/logkit-keygen.sh` step, and it cannot be automated for you — a fork that
/// ships this constant is encrypting its users' logs to a key the template author also holds.
public enum BuiltInRecipientKey {
    public static let keyID: UInt32 = 3_176_004_453

    public static let publicKeyBase64 = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEwPp2Z41n8gZkAoYhz71M45d7f3EBgZOJNk3NDMkWNEV2q37K8HfgDK9MqmxPAljE42Vcc/amMb2WQDiJpWKCmg=="
}
