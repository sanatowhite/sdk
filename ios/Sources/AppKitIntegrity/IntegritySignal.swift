import Foundation

/// One observation that contributed to an `IntegrityReport`.
///
/// `id` is a **stable, closed vocabulary, coarse by category** — `jailbreak_path`, `system_writable`,
/// `maps_frida`, `signature_mismatch` … — and the same string is what Android `:integritykit` emits
/// for the same condition, so one dashboard can aggregate both platforms. The variable part (which
/// path, which image, which team) lives in `detail`, which is for humans and logs, never for
/// grouping: an id whose shape changes per device would blow up the cardinality of the table it
/// feeds. Never rename an id that has shipped — add a new one.
public struct IntegritySignal: Equatable, Sendable {
    public let id: String
    public let detail: String

    public init(id: String, detail: String) {
        self.id = id
        self.detail = detail
    }
}

/// How much one indicator is worth on its own.
///
/// `suspicious` = a benign environment *could* show this (a path that exists on disk, a URL scheme
/// somebody registered). `strong` = an unmodified sandbox cannot produce it at all. The distinction
/// is the whole reason the report has three confidence levels rather than a boolean.
public enum IntegritySignalWeight: Equatable, Sendable {
    case suspicious
    case strong
}

/// Every id this module can emit. Kept in one place because the ids are a protocol with the Android
/// side, and because tests assert on them.
public enum IntegritySignalID {
    // MARK: Root / jailbreak family — produced by `JailbreakEvaluator`

    /// A jailbreak artifact on disk (Cydia/Sileo/apt/`sshd`/`bash`/`/var/jb`/MobileSubstrate).
    public static let jailbreakPath = "jailbreak_path"
    /// The Frida server on disk. Its own id, like Android's `frida_path`: a different tool, a
    /// different story for whoever reads the report.
    public static let fridaPath = "frida_path"
    /// A URL scheme only jailbreak package managers/tweak tools register. iOS-specific (Android has
    /// no equivalent probe).
    public static let jailbreakUrlScheme = "jailbreak_url_scheme"
    /// A system location this process can write to. Same id and meaning as Android's.
    public static let systemWritable = "system_writable"
    /// Frida code mapped into **our own** process. Same id and meaning as Android's `maps_frida`.
    public static let mapsFrida = "maps_frida"
    /// Cydia Substrate in-process (the classic tweak injector).
    public static let mapsSubstrate = "maps_substrate"
    /// Substitute (`libsubstitute`) in-process.
    public static let mapsSubstitute = "maps_substitute"
    /// ElleKit in-process — the rootless-era Substrate replacement (Dopamine / palera1n).
    public static let mapsEllekit = "maps_ellekit"
    /// `fork()` reported success; the sandbox should have denied it.
    public static let forkSucceeded = "fork_succeeded"

    // MARK: Signature family — produced by `Integrity`, never counted into `rootConfidence`

    /// The identity is readable and is not the expected one. Same id as Android's.
    public static let signatureMismatch = "signature_mismatch"
    /// The identity could not be read. A signal, not a pass: "we could not tell" has to be visible
    /// in the very list of observations the host reports on.
    public static let signatureUnknown = "signature_unknown"
}
