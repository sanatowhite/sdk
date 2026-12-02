import Foundation

/// Where the "last auto check day" is remembered.
///
/// Mirrors Android `:updatechecker`'s `UpdateCheckPrefs` (`SharedPreferences`), with the
/// storage behind a protocol so the once-a-day rule is testable without touching defaults.
public protocol AutoCheckStore: AnyObject {
    /// Calendar day key of the last automatic check, or `nil` if there has never been one.
    var lastAutoCheckDay: String? { get set }
}

/// `UserDefaults`-backed store. Key names mirror the Android ones on purpose, so a future
/// cross-platform debugging session reads the same words.
public final class UserDefaultsAutoCheckStore: AutoCheckStore {
    private static let key = "last_auto_check_day"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var lastAutoCheckDay: String? {
        get { defaults.string(forKey: Self.key) }
        set { defaults.set(newValue, forKey: Self.key) }
    }
}

/// In-memory store for tests and for hosts that keep their own settings storage.
public final class InMemoryAutoCheckStore: AutoCheckStore {
    public var lastAutoCheckDay: String?

    public init(lastAutoCheckDay: String? = nil) {
        self.lastAutoCheckDay = lastAutoCheckDay
    }
}

/// The once-per-calendar-day rule for automatic update checks.
///
/// Android equivalent: `UpdateCheckPrefs.shouldAutoCheck(context, todayMillis)` /
/// `markChecked(context, todayMillis)`. Semantics are deliberately identical:
///
/// - never checked before → `true`
/// - already checked today (same calendar day, local time zone) → `false`
/// - any earlier day → `true`
///
/// The comparison is a string equality on a `yyyy-MM-dd` key rather than a duration, and that
/// is the whole point: a user who opens the app at 23:59 and again at 00:01 should get a check
/// on both sides of midnight, and a device clock moving backwards must not lock checks out for
/// a day. `calendar`/`timeZone` are injected so both edges are testable.
public struct AutoCheckPolicy {
    private let store: any AutoCheckStore
    private let calendar: Calendar
    private let now: () -> Date

    public init(
        store: any AutoCheckStore = UserDefaultsAutoCheckStore(),
        calendar: Calendar = .current,
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.calendar = calendar
        self.now = now
    }

    /// `true` when the automatic check has not run yet today.
    public func shouldAutoCheck(now instant: Date? = nil) -> Bool {
        let today = dayKey(for: instant ?? now())
        guard let last = store.lastAutoCheckDay else { return true }
        return last != today
    }

    /// Records that an automatic check ran at `instant` (defaults to "now").
    public func markChecked(now instant: Date? = nil) {
        store.lastAutoCheckDay = dayKey(for: instant ?? now())
    }

    /// `yyyy-MM-dd` in this policy's calendar/time zone. Built by hand rather than through
    /// `DateFormatter` so it is pure, locale-independent and cheap enough to call per launch.
    func dayKey(for date: Date) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}
