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
        // opt-out, matching Android's `UserSettings.telemetryEnabled`: a fresh clone reports
        // crashes and basic analytics, and the settings switch actually turns that off.
        // Jurisdictions that require prior consent flip this to `false` on first launch and use
        // `consentVersion` to tell "not asked yet" from "said no" — same contract as Android.
        telemetryEnabled: Bool = true,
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
