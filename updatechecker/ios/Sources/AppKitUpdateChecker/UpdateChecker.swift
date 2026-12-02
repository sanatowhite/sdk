import Foundation

/// In-app update check.
///
/// Mirrors Android `:updatechecker`'s `UpdateChecker` in flow (fetch config → compare → decide
/// → remember), with the delivery step replaced by "open the App Store". Everything is
/// injected so the whole decision is testable without a network.
public final class UpdateChecker {
    private let configURL: URL
    private let fetcher: any ConfigFetcher
    private let currentVersionReader: any CurrentVersionReader
    private let skippedVersionStore: any SkippedVersionStore
    private let autoCheckPolicy: AutoCheckPolicy

    public init(
        configURL: URL,
        fetcher: any ConfigFetcher = URLSessionConfigFetcher(),
        currentVersionReader: any CurrentVersionReader = BundleCurrentVersionReader(),
        skippedVersionStore: any SkippedVersionStore = UserDefaultsSkippedVersionStore(),
        autoCheckPolicy: AutoCheckPolicy = AutoCheckPolicy()
    ) {
        self.configURL = configURL
        self.fetcher = fetcher
        self.currentVersionReader = currentVersionReader
        self.skippedVersionStore = skippedVersionStore
        self.autoCheckPolicy = autoCheckPolicy
    }

    /// Whether the host should run an *automatic* (non-user-initiated) check right now.
    ///
    /// Mirrors Android `UpdateChecker.shouldAutoCheck(context)`: at most one automatic check per
    /// calendar day. A user-initiated `check()` is never throttled by this — it is the host's
    /// call which one it is running.
    public func shouldAutoCheck(now instant: Date? = nil) -> Bool {
        autoCheckPolicy.shouldAutoCheck(now: instant)
    }

    /// Records that an automatic check ran. Call it right after an automatic `check()`,
    /// regardless of the result — a failed check must not be retried on every launch.
    public func markAutoChecked(now instant: Date? = nil) {
        autoCheckPolicy.markChecked(now: instant)
    }

    /// Fetches, parses, compares. Never throws — every failure becomes `.error`, because an
    /// update check must never be able to break an app launch.
    public func check() async -> UpdateResult {
        // Same rule as Android's `UpdateUrlPolicy`: a plain-http config document can be rewritten
        // in transit together with the version/build it announces, so the transport is not left to
        // `URLSession`'s redirect defaults. Rejected as a normal `.error`, never thrown.
        let scheme = configURL.scheme?.lowercased()
        guard scheme == "https", let host = configURL.host, !host.isEmpty else {
            return .error(
                UpdateCheckerError.insecureConfigURL(configURL.absoluteString).localizedDescription
            )
        }
        do {
            let data = try await fetcher.fetch(configURL)
            let info = try UpdateConfigParser.parse(data)
            let current = UpdateVersion(
                versionCode: currentVersionReader.versionCode,
                versionName: currentVersionReader.versionName
            )
            let remote = UpdateVersion(
                versionCode: info.versionCode,
                versionName: info.versionName
            )

            if isSkipped(info: info) {
                return .upToDate
            }
            return VersionCompare.isNewer(remote: remote, current: current)
                ? .available(info)
                : .upToDate
        } catch {
            return .error(error.localizedDescription)
        }
    }

    /// Suppresses the prompt for `versionCode` and anything not newer. A later `check()` whose
    /// remote build is strictly newer prompts again.
    ///
    /// A non-positive value is ignored rather than stored: `0` is what "this build has no usable
    /// number" looks like everywhere else in this module (`BundleCurrentVersionReader` returns it for
    /// a dotted `CFBundleVersion`), and persisting it would suppress **every** future prompt — see
    /// `isSkipped(info:)`. There is no "unskip" API for a host to recover with.
    public func skipVersion(_ versionCode: Int) {
        guard versionCode > 0 else { return }
        skippedVersionStore.skippedVersionCode = versionCode
    }

    public var skippedVersionCode: Int? {
        skippedVersionStore.skippedVersionCode
    }

    private func isSkipped(info: UpdateInfo) -> Bool {
        // A non-positive stored value is "no usable skip", not "skip everything":
        // `isNewer(remote:current:)` answers `false` for an unusable number, and negating that would
        // turn a single bad persisted value into "never prompt again". It is also how a value written
        // by an older build of the host (or a migrated legacy key) is survived.
        guard let skipped = skippedVersionStore.skippedVersionCode, skipped > 0 else { return false }
        return !VersionCompare.isNewer(remoteVersionCode: info.versionCode, currentVersionCode: skipped)
    }
}
