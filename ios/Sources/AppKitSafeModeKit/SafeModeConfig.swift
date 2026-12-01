import Foundation

/// Safe-mode configuration.
///
/// Android's `SafeModeConfig` names two `activity-alias`es because that is how an Android
/// launcher icon is swapped. iOS has no launcher alias, so the disguise is implemented at the
/// **scene** level instead: the app keeps its icon and shows a decoy web page until the unlock
/// gesture + device-owner authentication succeed. The fields below therefore describe the
/// gesture and the decoy, not component names — a difference that is genuinely platform-forced,
/// not a simplification.
public struct SafeModeConfig {
    /// Loaded by the decoy page. `https`/`http` only — same restriction as the Android config,
    /// because a non-web scheme would let a URL decide to open arbitrary app content.
    public var decoyURL: URL
    /// How long the pull-down gesture must be held. Defaults to the Android default.
    public var holdDurationMillis: Int
    /// Grace period before returning from the background re-locks. `0` = lock immediately.
    public var gracePeriodMillis: Int
    /// Whether locking the device locks safe mode.
    public var lockOnScreenOff: Bool
    /// Host hook: "don't lock right now" (e.g. a video is playing). Must be a pure in-memory
    /// check — it is called from lifecycle callbacks. Returning `false` later requires the host
    /// to call `SafeMode.onKeepAliveEnded()` or safe mode will stay unlocked.
    public var keepAliveWhile: () -> Bool

    public init(
        decoyURL: URL = URL(string: "https://m.baidu.com")!,
        holdDurationMillis: Int = SafeModeDefaults.holdDurationMillis,
        gracePeriodMillis: Int = SafeModeDefaults.gracePeriodMillis,
        lockOnScreenOff: Bool = true,
        keepAliveWhile: @escaping () -> Bool = { false }
    ) {
        self.decoyURL = decoyURL
        self.holdDurationMillis = max(0, holdDurationMillis)
        self.gracePeriodMillis = max(0, gracePeriodMillis)
        self.lockOnScreenOff = lockOnScreenOff
        self.keepAliveWhile = keepAliveWhile
    }

    public static let `default` = SafeModeConfig()
}

public enum SafeModeDefaults {
    public static let holdDurationMillis = 1_500
    public static let gracePeriodMillis = 0
    /// The choice list a settings screen should offer, matching Android's
    /// `HOLD_DURATION_OPTIONS_MS`.
    public static let holdDurationOptionsMillis = [500, 1_000, 1_500, 2_000, 3_000]
    public static let gracePeriodOptionsMillis = [0, 15_000, 30_000, 60_000, 300_000]
}

/// Where the enable/hold/grace flags persist.
///
/// A protocol so a host can back it with an app group or the keychain — and so tests don't need
/// `UserDefaults`. Android uses `SharedPreferences` directly; that is not possible to fake, which
/// is exactly why this seam exists here.
public protocol SafeModeSettingsStore: AnyObject {
    var isEnabled: Bool { get set }
    var holdDurationMillis: Int? { get set }
    var gracePeriodMillis: Int? { get set }
    var lockOnScreenOff: Bool? { get set }
}

public final class UserDefaultsSafeModeSettingsStore: SafeModeSettingsStore {
    private let defaults: UserDefaults
    private let prefix: String

    public init(defaults: UserDefaults = .standard, prefix: String = "io.sanato.appkit.safemode") {
        self.defaults = defaults
        self.prefix = prefix
    }

    public var isEnabled: Bool {
        get { defaults.bool(forKey: "\(prefix).enabled") }
        set { defaults.set(newValue, forKey: "\(prefix).enabled") }
    }

    public var holdDurationMillis: Int? {
        get { defaults.object(forKey: "\(prefix).hold-ms") as? Int }
        set { setOptional(newValue, key: "\(prefix).hold-ms") }
    }

    public var gracePeriodMillis: Int? {
        get { defaults.object(forKey: "\(prefix).grace-ms") as? Int }
        set { setOptional(newValue, key: "\(prefix).grace-ms") }
    }

    public var lockOnScreenOff: Bool? {
        get { defaults.object(forKey: "\(prefix).lock-on-screen-off") as? Bool }
        set { setOptional(newValue, key: "\(prefix).lock-on-screen-off") }
    }

    private func setOptional(_ value: Int?, key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private func setOptional(_ value: Bool?, key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

public final class InMemorySafeModeSettingsStore: SafeModeSettingsStore {
    public var isEnabled: Bool = false
    public var holdDurationMillis: Int?
    public var gracePeriodMillis: Int?
    public var lockOnScreenOff: Bool?

    public init() {}
}
