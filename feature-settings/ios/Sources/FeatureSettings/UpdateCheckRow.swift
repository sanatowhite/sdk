import Foundation

/// Which kind of update check a caller is about to run.
///
/// The distinction exists because `AppKitUpdateChecker` deliberately throttles **only** the automatic
/// one: `AutoCheckPolicy` / `shouldAutoCheck(now:)` / `markAutoChecked(now:)` implement "at most one
/// launch-time check per calendar day". A user tapping "Check for updates" must never be gated by that
/// — the row would otherwise be a button that silently does nothing for the rest of the day after the
/// app's own launch check ran. So the host consults `shouldAutoCheck` for `.automatic` and never for
/// `.manual`:
///
/// ```swift
/// // launch (automatic):
/// if checker.shouldAutoCheck() { _ = await checker.check(); checker.markAutoChecked() }
///
/// // settings row (manual):
/// let result = await checker.check()   // no shouldAutoCheck / markAutoChecked around it
/// updateCheckState = UpdateCheckState(result)
/// ```
///
/// `isThrottled` encodes that rule as a value so a host (and this module's tests) can assert on it
/// instead of re-deriving it from prose.
public enum UpdateCheckTrigger: Equatable, Sendable {
    case manual
    case automatic

    public var isThrottled: Bool { self == .automatic }

    /// Whether the caller should ask the checker before running (`shouldAutoCheck`). Only automatic
    /// checks are pre-flighted; a manual check has no pre-flight at all.
    public var requiresPolicyPreflight: Bool { isThrottled }
}

/// What the settings row is currently showing.
///
/// Deliberately **shape-compatible with `AppKitUpdateChecker.UpdateResult`** without importing it
/// (this target has no `AppKitUpdateChecker` edge — see `docs/ios-architecture.md`), so the host's mapping stays a
/// three-line `switch`:
///
/// ```swift
/// init(_ result: UpdateResult) {
///     switch result {
///     case .available(let info): self = .updateAvailable(versionName: info.versionName)
///     case .upToDate: self = .upToDate
///     case .error(let message): self = .failed(message)
///     }
/// }
/// ```
public enum UpdateCheckState: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    /// Showing the prompt itself is the host's job (`FeatureUpdate.UpdateDialog`); the row just
    /// reports what the last check found.
    case updateAvailable(versionName: String)
    /// The message is diagnostic (Android's `UpdateResult.error` carries the same kind of string). The
    /// row shows it because a failed manual check must not look like a successful one.
    case failed(String)
}

/// The row's rendering inputs, as a value.
///
/// The three things this encodes are the ones that go wrong in a settings list: a row that keeps
/// saying "Check for updates" while a check is running, a row that stays tappable during the check
/// (double-tap → two requests), and a failure that renders as success.
public struct UpdateCheckRowModel: Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    public let isBusy: Bool
    public let isEnabled: Bool
    /// The last check failed. The row paints the subtitle with the danger colour in that case — "could
    /// not check" and "you're up to date" must not look alike.
    public let isFailure: Bool

    public init(state: UpdateCheckState, texts: SettingsTexts = .default) {
        self.title = texts.checkForUpdatesTitle
        self.isFailure = {
            if case .failed = state { return true }
            return false
        }()
        switch state {
        case .idle:
            self.subtitle = nil
            self.isBusy = false
            self.isEnabled = true
        case .checking:
            self.subtitle = texts.checkingForUpdatesText
            self.isBusy = true
            self.isEnabled = false
        case .upToDate:
            self.subtitle = texts.upToDateText
            self.isBusy = false
            self.isEnabled = true
        case let .updateAvailable(versionName):
            self.subtitle = texts.updateAvailableText(versionName: versionName)
            self.isBusy = false
            self.isEnabled = true
        case .failed:
            self.subtitle = texts.updateCheckFailedText
            self.isBusy = false
            self.isEnabled = true
        }
    }
}
