import Foundation

/// One release's highlights.
///
/// Android reads these from a host-supplied JSON raw resource (`ChangelogReader`); a Swift package has
/// no `R.raw`, so the host builds the array directly. The fields are the same, which is what lets the
/// About page and the What's New sheet share one source.
public struct ChangelogEntry: Identifiable, Equatable, Sendable {
    public let versionCode: Int
    public let versionName: String
    /// Free-form display string (`"2026-01-01"`). Not parsed: a changelog is not a schedule.
    public let date: String
    public let highlights: [String]

    public var id: Int { versionCode }

    public init(versionCode: Int, versionName: String, date: String, highlights: [String]) {
        self.versionCode = versionCode
        self.versionName = versionName
        self.date = date
        self.highlights = highlights
    }
}

/// What the host should do about "What's New" on this launch.
///
/// The three cases exist to express one rule that Android paid for with a bug: **an unread stored
/// version is not "already seen"**. `WhatsNewViewModel` keeps `shouldShow: StateFlow<Boolean?>` (null =
/// unknown) because defaulting the *unspecified* case to `false` makes the caller mark the version as
/// seen before the real value arrives, and the sheet then never shows again.
public enum WhatsNewDecision: Equatable, Sendable {
    /// The stored version hasn't been read yet. Do nothing — neither show nor mark seen.
    case waiting
    /// Nothing to show (fresh install, or already seen this build).
    case hidden
    case show(ChangelogEntry)
}

public enum ChangelogCatalog {
    /// `lastSeenVersionCode` must be a **seen** version, `0` meaning "never seen anything".
    ///
    /// A fresh install (`0`) never shows the sheet: there is no previous version to compare against,
    /// and the user has no expectations to update. Mirrors Android's
    /// `lastSeenVersionCode in 1 until currentVersionCode` exactly, including the two edge cases that
    /// expression is easy to get wrong: `0` → `false`, and `current > lastSeen` → `true`.
    ///
    /// The `guard` is not defensive noise: Kotlin's `1 until 0` is an empty range, Swift's `1..<0` is
    /// a **fatal trap**. `currentVersionCode` comes from the host's `CFBundleVersion`, and
    /// `BundleCurrentVersionReader` (this SDK's own reader) returns `0` for a dotted build number like
    /// `"1.2.3"` — so `(1..<currentVersionCode)` would crash the settings screen at launch for exactly
    /// the build-number mistake the rest of the module is written to tolerate.
    public static func shouldShowWhatsNew(lastSeenVersionCode: Int, currentVersionCode: Int) -> Bool {
        guard currentVersionCode > 1 else { return false }
        return (1..<currentVersionCode).contains(lastSeenVersionCode)
    }

    /// The entry describing *this* build. Other entries are history for the About page and must not be
    /// presented as "what's new in this version".
    public static func latestEntry(forVersionCode versionCode: Int, in entries: [ChangelogEntry]) -> ChangelogEntry? {
        entries.first { $0.versionCode == versionCode }
    }

    /// Entries strictly newer than `versionCode`, newest first — the About page's changelog section.
    public static func entries(newerThan versionCode: Int, in entries: [ChangelogEntry]) -> [ChangelogEntry] {
        entries
            .filter { $0.versionCode > versionCode }
            .sorted { $0.versionCode > $1.versionCode }
    }

    /// The whole decision, in one pure function.
    ///
    /// `lastSeenVersionCode: nil` means "the settings store has not produced a value yet" and maps to
    /// `.waiting`; the host must not call `setLastSeenWhatsNewVersionCode` until the decision is
    /// `.hidden` or the sheet was dismissed.
    public static func decision(
        lastSeenVersionCode: Int?,
        currentVersionCode: Int,
        entries: [ChangelogEntry]
    ) -> WhatsNewDecision {
        guard let lastSeenVersionCode else { return .waiting }
        guard shouldShowWhatsNew(lastSeenVersionCode: lastSeenVersionCode, currentVersionCode: currentVersionCode) else {
            return .hidden
        }
        guard let entry = latestEntry(forVersionCode: currentVersionCode, in: entries) else {
            // An upgrade with no entry for this build: nothing to show, but the business of "this
            // build has been seen" is still the host's to record (it is what stops the check from
            // repeating forever).
            return .hidden
        }
        return .show(entry)
    }
}
