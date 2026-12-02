import AppKitCommon
import Foundation

/// The settings contract.
///
/// Kotlin's `Flow<UserSettings>` (`val settings: Flow<UserSettings>`) maps to `observe()`,
/// and Kotlin's `suspend fun setX(...)` maps to `async` setters. Both are kept side by side
/// on purpose: a screen needs to *read* a stream, a toggle needs to *write* one field, and
/// forcing the write through the stream would add a round trip before the UI updates.
public protocol UserSettingsRepository: AnyObject {
    /// Current value, synchronously — safe to read during `body` of a SwiftUI view on first
    /// render, before any stream emission has arrived.
    var current: UserSettings { get }

    /// Emits the current value immediately, then one value per change.
    func observe() -> AsyncStream<UserSettings>

    @discardableResult func setThemeMode(_ mode: ThemeMode) async -> AppResult<Void>
    @discardableResult func setDynamicColorEnabled(_ enabled: Bool) async -> AppResult<Void>
    @discardableResult func setNotificationsEnabled(_ enabled: Bool) async -> AppResult<Void>
    @discardableResult func setTelemetryEnabled(_ enabled: Bool) async -> AppResult<Void>
    @discardableResult func setConsentVersion(_ version: Int) async -> AppResult<Void>
    @discardableResult func setLastSeenWhatsNewVersionCode(_ versionCode: Int) async -> AppResult<Void>

    /// Portable settings snapshot (JSON) for the host's own backup flow.
    ///
    /// This is the only thing in `AppKitData` that can genuinely fail, which is why this
    /// module keeps the `AppKitCommon` edge exactly like Android's `:core-data` keeps its
    /// `:core-common` edge: results, not thrown errors, cross the public boundary.
    func exportSnapshot() -> AppResult<Data>

    /// Applies a snapshot produced by `exportSnapshot()`.
    @discardableResult func importSnapshot(_ data: Data) async -> AppResult<UserSettings>
}

/// What a failed settings read/write looks like. Kept local to this module — the same rule
/// as `AppError`/`AuthError`/`DownloadError`: a domain error belongs to the capability that
/// raises it.
public struct UserSettingsError: Error, LocalizedError {
    public enum Kind: String, Sendable {
        case corruptStore
        case unsupportedSnapshot
    }

    public let kind: Kind
    public let underlying: (any Error)?

    public init(kind: Kind, underlying: (any Error)? = nil) {
        self.kind = kind
        self.underlying = underlying
    }

    public var errorDescription: String? {
        switch kind {
        case .corruptStore: return "Stored settings could not be read."
        case .unsupportedSnapshot: return "Settings snapshot is not recognised."
        }
    }
}
