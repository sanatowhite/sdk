import Foundation

/// Zero-configuration description of the running build.
///
/// Mirrors Android's `AppBuildInfo`, which reads from `PackageManager` precisely because a
/// library module cannot see the consuming app's `BuildConfig`. The iOS equivalent of that
/// rule: read `Bundle.main`'s `Info.plist` keys (`CFBundleIdentifier`, `CFBundleShortVersionString`,
/// `CFBundleVersion`), never a host-defined constant the SDK would have to be told about.
public struct AppBuildInfo: Equatable {
    /// Android's `applicationId` equivalent (`CFBundleIdentifier`).
    public let bundleIdentifier: String
    /// Android's `appLabel` equivalent (`CFBundleDisplayName`, falling back to `CFBundleName`).
    public let appName: String
    /// User-visible marketing version (`CFBundleShortVersionString`), e.g. `"1.4.0"`.
    public let versionName: String
    /// Raw build number (`CFBundleVersion`) — a *string* on Apple platforms, because
    /// `"1.2.3"` is legal. Never parse this yourself; use `versionCode` or the
    /// update checker's comparator.
    public let buildNumber: String
    /// Monotonic integer projection of `buildNumber`: its integer value when
    /// `CFBundleVersion` is purely numeric, `0` otherwise. This is what
    /// `AppKitUpdateChecker` compares first — matching Android's `versionCode`-based
    /// comparison — and the dotted-string comparator is only the fallback.
    public let versionCode: Int
    /// Usually empty: AppKit has no build-time codegen step to inject a SHA. Hosts that
    /// want a real value pass it in (see `AppBuildInfo/Resolver`).
    public let gitSHA: String
    /// Epoch millis, `0` when unknown.
    public let buildTimeMillis: Int64
    public let isDebugBuild: Bool

    public init(
        bundleIdentifier: String,
        appName: String,
        versionName: String,
        buildNumber: String,
        versionCode: Int,
        gitSHA: String = "",
        buildTimeMillis: Int64 = 0,
        isDebugBuild: Bool
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.versionName = versionName
        self.buildNumber = buildNumber
        self.versionCode = versionCode
        self.gitSHA = gitSHA
        self.buildTimeMillis = buildTimeMillis
        self.isDebugBuild = isDebugBuild
    }

    /// `"-"` when nothing was injected (the default for a plain `#if DEBUG` build).
    public func formattedBuildTime(
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard buildTimeMillis > 0 else { return "-" }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(
            from: Date(timeIntervalSince1970: TimeInterval(buildTimeMillis) / 1000)
        )
    }

    /// `"1.4.0 (42)"` — the shape every About screen and bug report wants.
    public var displayVersion: String {
        buildNumber.isEmpty || buildNumber == versionName
            ? versionName
            : "\(versionName) (\(buildNumber))"
    }
}

extension AppBuildInfo {
    /// Reads the values straight out of a `Bundle`.
    ///
    /// - Parameters:
    ///   - bundle: defaults to `.main`. Tests pass their own bundle or a synthesized one.
    ///   - environment: defaults to the runtime probe; pass a stub to force a value.
    ///   - gitSHA/buildTimeMillis: no build-time codegen exists in this package, so a host
    ///     that wants real values injects them here rather than AppKit guessing.
    public static func current(
        bundle: Bundle = .main,
        environment: BuildEnvironment = RuntimeBuildEnvironment.makeCurrent(),
        gitSHA: String = "",
        buildTimeMillis: Int64 = 0
    ) -> AppBuildInfo {
        let info = bundle.infoDictionary ?? [:]
        let versionName = info["CFBundleShortVersionString"] as? String ?? ""
        let buildNumber = info["CFBundleVersion"] as? String ?? ""
        let appName =
            (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? bundle.bundleIdentifier
            ?? ""
        return AppBuildInfo(
            bundleIdentifier: bundle.bundleIdentifier ?? "",
            appName: appName,
            versionName: versionName,
            buildNumber: buildNumber,
            versionCode: numericVersionCode(from: buildNumber),
            gitSHA: gitSHA,
            buildTimeMillis: buildTimeMillis,
            isDebugBuild: environment.isDebugBuild
        )
    }

    /// `"42" -> 42`, `"1.2.3" -> 0`, `"" -> 0`. Overflow-safe.
    public static func numericVersionCode(from buildNumber: String) -> Int {
        guard !buildNumber.isEmpty,
              buildNumber.allSatisfy(\.isNumber),
              let value = Int(buildNumber)
        else {
            return 0
        }
        return value
    }
}
