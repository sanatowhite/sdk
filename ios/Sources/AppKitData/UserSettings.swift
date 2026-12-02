import Foundation

public enum ThemeMode: String, CaseIterable, Sendable, Codable {
    case system
    case light
    case dark
}

/// Persisted user preferences.
///
/// Mirrors Android `:core-data`'s `UserSettings` field for field, minus Android-only fields.
/// `dynamicColorEnabled` is kept even though iOS 16 has no Material You equivalent: the
/// corresponding iOS behaviour is "follow the system tint", which some hosts do want to
/// expose as a toggle, and dropping the field would make the two platforms' settings screens
/// diverge for no reason.
public struct UserSettings: Equatable, Sendable, Codable {
    public var themeMode: ThemeMode
    public var dynamicColorEnabled: Bool
    public var notificationsEnabled: Bool
    public var telemetryEnabled: Bool
    public var consentVersion: Int
    /// Written on fresh install too — otherwise the first launch would immediately show the
    /// "What's New" screen (Android's `:core-data` makes the same point).
    public var lastSeenWhatsNewVersionCode: Int

    public init(
        themeMode: ThemeMode = .system,
        dynamicColorEnabled: Bool = true,
        notificationsEnabled: Bool = true,
        // opt-in, matching Android's `UserSettings.telemetryEnabled`. `true + consentVersion 0`
        // encoded "never asked, therefore consented": events and crashes were already leaving the
        // device before the user saw any prompt. Keep `consentVersion` to tell "not asked yet"
        // from "said no" — those two are equal in effect, not in meaning.
        telemetryEnabled: Bool = false,
        consentVersion: Int = 0,
        lastSeenWhatsNewVersionCode: Int = 0
    ) {
        self.themeMode = themeMode
        self.dynamicColorEnabled = dynamicColorEnabled
        self.notificationsEnabled = notificationsEnabled
        self.telemetryEnabled = telemetryEnabled
        self.consentVersion = consentVersion
        self.lastSeenWhatsNewVersionCode = lastSeenWhatsNewVersionCode
    }

    public static let defaults = UserSettings()
}
