import AppKitCommon
import Foundation

/// `UserDefaults`-backed settings store — the iOS equivalent of Android's DataStore
/// Preferences implementation.
///
/// Storage shape: **one JSON blob under one key**, not one key per field. Reasons:
/// - a future field addition is a `Codable` default, not a migration;
/// - "all settings at once" (the only thing a screen ever needs) is a single read;
/// - a partially-written state is impossible.
///
/// `UserDefaults` is not transactional, so `current` is also cached in memory under a lock —
/// `UserDefaults` itself is thread-safe but re-decoding JSON on every `body` evaluation is not
/// acceptable. Writes update memory first, then disk.
///
/// `@unchecked Sendable` because the class is a shared singleton in practice while every stored
/// property is either immutable (`defaults`, `storageKey`) or only touched with `lock` held
/// (`cached`, `observers`); `UserDefaults` is documented thread-safe and is used as such. Encoding
/// deliberately uses a fresh `JSONEncoder` per call rather than a shared stored one — `persist(_:)`
/// runs *outside* the lock (disk I/O must not be serialized behind in-memory reads), so a shared
/// encoder would have been the one field this claim could not cover.
public final class UserDefaultsUserSettingsRepository: UserSettingsRepository, @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()
    private var cached: UserSettings
    private var observers: [UUID: AsyncStream<UserSettings>.Continuation] = [:]

    public init(
        defaults: UserDefaults = .standard,
        storageKey: String = "io.sanato.appkit.data.user-settings"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        // "No key" and "key present but undecodable" are different states and must not collapse
        // into the same branch. Absent means never written → defaults. Undecodable means the schema
        // moved under us (a renamed `ThemeMode` case, a downgrade to an older build, a truncated
        // blob) — and falling back to defaults *while leaving the bad blob in place* is a write
        // hazard, because the next `mutate` persists `.defaults` over it: `telemetryEnabled` flips
        // back to true and `consentVersion` resets to 0. So the bytes are moved aside under
        // `<key>.unreadable` first, then defaults are adopted. A later version can still attempt a
        // recovery; nothing is silently destroyed.
        if let data = defaults.data(forKey: storageKey) {
            if let decoded = Self.decode(data) {
                self.cached = decoded
            } else {
                defaults.set(data, forKey: storageKey + ".unreadable")
                defaults.removeObject(forKey: storageKey)
                self.cached = .defaults
            }
        } else {
            self.cached = .defaults
        }
    }

    public var current: UserSettings {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    public func observe() -> AsyncStream<UserSettings> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            continuation.yield(cached)
            observers[id] = continuation
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.observers.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    @discardableResult
    public func setThemeMode(_ mode: ThemeMode) async -> AppResult<Void> {
        mutate { $0.themeMode = mode }
    }

    @discardableResult
    public func setDynamicColorEnabled(_ enabled: Bool) async -> AppResult<Void> {
        mutate { $0.dynamicColorEnabled = enabled }
    }

    @discardableResult
    public func setNotificationsEnabled(_ enabled: Bool) async -> AppResult<Void> {
        mutate { $0.notificationsEnabled = enabled }
    }

    @discardableResult
    public func setTelemetryEnabled(_ enabled: Bool) async -> AppResult<Void> {
        mutate { $0.telemetryEnabled = enabled }
    }

    @discardableResult
    public func setConsentVersion(_ version: Int) async -> AppResult<Void> {
        mutate { $0.consentVersion = version }
    }

    @discardableResult
    public func setLastSeenWhatsNewVersionCode(_ versionCode: Int) async -> AppResult<Void> {
        mutate { $0.lastSeenWhatsNewVersionCode = versionCode }
    }

    public func exportSnapshot() -> AppResult<Data> {
        do {
            return .success(try JSONEncoder().encode(current))
        } catch {
            return .failure(UserSettingsError(kind: .corruptStore, underlying: error))
        }
    }

    public func importSnapshot(_ data: Data) async -> AppResult<UserSettings> {
        guard let decoded = Self.decode(data) else {
            return .failure(UserSettingsError(kind: .unsupportedSnapshot))
        }
        apply(decoded)
        return .success(decoded)
    }

    /// Swap the cached value and notify. Synchronous on purpose: `NSLock` must never be held across
    /// an `await`, and the notifying `yield` calls must all happen under the same lock ordering.
    private func apply(_ settings: UserSettings) {
        lock.lock()
        cached = settings
        observers.values.forEach { $0.yield(settings) }
        lock.unlock()
        persist(settings)
    }

    // MARK: - Internals

    @discardableResult
    private func mutate(_ transform: (inout UserSettings) -> Void) -> AppResult<Void> {
        lock.lock()
        var updated = cached
        transform(&updated)
        cached = updated
        // Notify while holding the lock: a continuation that re-enters `current` would
        // deadlock, so `yield` is the only call made here and it does not re-enter.
        observers.values.forEach { $0.yield(updated) }
        lock.unlock()
        persist(updated)
        return .success(())
    }

    private func persist(_ settings: UserSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: storageKey)
    }

    static func decode(_ data: Data?) -> UserSettings? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(UserSettings.self, from: data)
    }
}
