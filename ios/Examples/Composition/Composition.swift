//
// Composition.swift — the iOS counterpart of the Android side's Hilt assembly layer.
//
// **This file is deliberately not part of the package's target list.** It exists as a
// compile-checked reference (see `ios/README.md` → "组合根") for the one wiring job that, on
// Android, is done by `-hilt` companion modules. On iOS there are no `-hilt` companions: the
// equivalent is a single composition root that constructs concrete implementations and hands them
// out as protocols. Nothing here is magic — that is the point, since a DI framework would have to
// be a dependency of every module, which is exactly what the tier rules forbid.
//
// Copy this file into your app target (or into a `Sources/AppComposition` target of your own
// package) and adjust. It has no `@main` and no state of its own beyond the singletons it builds.
//

#if canImport(SwiftUI)
import SwiftUI
#endif
import AppKitAuth
import AppKitBackupKit
import AppKitCommon
import AppKitData
import AppKitDownloadKit
import AppKitInit
import AppKitLogKit
import AppKitNet
import AppKitSafeModeKit
import AppKitTelemetry
import AppKitUI
import AppKitUpdateChecker
import FeatureAuth
import FeatureFeedback
import FeatureLicenses
import FeatureSettings
import FeatureUpdate
import Foundation

// MARK: - Cross-module bridges
//
// Two bridges live here and nowhere else. Both exist because two capability modules must not
// depend on each other (Android: `net-telemetry-hilt` and the app-level logkit bridge).

/// `AppKitNet` → `AppKitTelemetry`. Owned by the composition root so neither module needs an edge to
/// the other.
final class TelemetryNetworkMetricsSink: NetworkMetricsSink {
    private let telemetry: any Telemetry

    init(telemetry: any Telemetry) {
        self.telemetry = telemetry
    }

    func onRequestCompleted(_ metrics: NetworkRequestMetrics) {
        telemetry.networkRequest(
            NetworkRequestReport(
                routeTemplate: metrics.routeTemplate,
                method: metrics.method,
                httpStatus: metrics.httpStatus,
                totalMillis: metrics.totalMillis,
                failed: metrics.failed
            )
        )
    }
}

/// `AppKitTelemetry` → `AppKitLogKit`. The crash handler's only output channel.
///
/// Note the direction: telemetry owns `DiagnosticLogSink`, logkit knows nothing about telemetry.
/// Inverting it would give `AppKitTelemetry` a dependency on `AppKitLogKit` and break its tier rule.
final class LogKitDiagnosticLogSink: DiagnosticLogSink {
    private let logKit: LogKit

    init(logKit: LogKit) {
        self.logKit = logKit
    }

    func log(level: DiagnosticLevel, tag: String, message: String, error: (any Error)?) {
        switch level {
        case .debug: logKit.debug(message, tag: tag)
        case .info: logKit.info(message, tag: tag)
        case .warning: logKit.warning(message, tag: tag)
        case .error: logKit.error(message, tag: tag)
        case .fatal:
            logKit.fatal(tag: tag, message: message, error: error)
        }
    }
}

/// `AppKitAuth` → `AppKitNet`. The second bridge: the socket handshake needs a bearer token, but
/// `AppKitNet` must not know what auth is (Android: `auth-net-hilt`).
final class AuthWebSocketTokenProvider: WebSocketTokenProvider {
    private let tokens: any AuthTokenProvider

    init(tokens: any AuthTokenProvider) {
        self.tokens = tokens
    }

    func token() async throws -> String {
        try await tokens.currentToken()
    }
}

// MARK: - Composition root

/// Builds and owns every long-lived object in the app.
///
/// Construction order is the interesting part and is deliberately explicit:
///
/// 1. `LogKit` first, before anything else — a crash during the rest of the wiring must still leave
///    a log on disk (Android calls this out for `attachBaseContext`).
/// 2. `AppBuildInfo` — everything downstream asks "is this a debug build".
/// 3. `Telemetry` (and its sampling wrapper).
/// 4. Settings, then auth, then the network client (which needs the metrics sink), then the kits.
/// 5. `SafeMode` last: it may present the decoy immediately, which must not be raced by anything
///    that builds real UI.
public final class AppComposition {
    public let buildInfo: AppBuildInfo
    public let logKit = LogKit()
    public let diagnosticLogSink: any DiagnosticLogSink
    public let telemetry: any Telemetry
    public let settings: any UserSettingsRepository
    public let httpClientFactory: HttpClientFactory
    public let webSocketFactory: WebSocketFactory
    public let initializers: AppInitializers
    public let downloader: Downloader
    public let safeMode: SafeMode
    public let updateChecker: UpdateChecker

    /// A cloud backup backend. Left `nil` on purpose: the vendor-backed implementation is a
    /// documented blank (`AppKitBackupDrive` is not created by default — see README's
    /// "vendor leaf" section). A local folder store is wired by default instead.
    public let backupOrchestrator: BackupOrchestrator?

    public init(
        bundle: Bundle = .main,
        authRepository: (any AuthRepository)? = nil,
        authTokenProvider: (any AuthTokenProvider)? = nil,
        updateConfigURL: URL,
        backupDataSource: (any BackupDataSource)? = nil,
        backupRestoreTarget: (any BackupRestoreTarget)? = nil,
        backupPassphrase: (any PassphraseProvider)? = nil,
        safeModePresenter: (any SafeModeScenePresenter)? = nil,
        safeModeAuthenticator: (any SafeModeAuthenticator)? = nil
    ) {
        // 1 — logging, first and unconditionally. `install` never throws and never crashes.
        let buildInfo = AppBuildInfo.current(bundle: bundle)
        self.buildInfo = buildInfo
        logKit.install(
            config: LogKitConfig(
                mirrorToOSLog: buildInfo.isDebugBuild,
                metadata: [
                    "app": buildInfo.bundleIdentifier,
                    "version": buildInfo.versionName,
                    "build": buildInfo.buildNumber,
                ]
            )
        )
        let diagnosticSink = LogKitDiagnosticLogSink(logKit: logKit)
        self.diagnosticLogSink = diagnosticSink

        // 2 — telemetry. A debug log backend plus a session-sampled composite.
        let consoleTelemetry = OSLogTelemetry(
            subsystem: buildInfo.bundleIdentifier,
            enabled: buildInfo.isDebugBuild
        )
        let sampled = SamplingTelemetry(
            delegate: CompositeTelemetry([consoleTelemetry]),
            sampleRate: 0.1,
            // One draw per launch: per-event sampling would distort funnels.
            randomValue: Double.random(in: 0..<1)
        )
        self.telemetry = sampled

        // 3 — settings.
        self.settings = UserDefaultsUserSettingsRepository()

        // 4 — network.
        let metricsSink = TelemetryNetworkMetricsSink(telemetry: sampled)
        let httpClientFactory = HttpClientFactory(
            retryPolicy: RetryPolicy(),
            metricsSink: metricsSink
        )
        self.httpClientFactory = httpClientFactory
        self.webSocketFactory = WebSocketFactory(
            session: httpClientFactory.longLivedURLSession,
            tokenProvider: authTokenProvider.map(AuthWebSocketTokenProvider.init)
        )

        // 5 — kits.
        self.downloader = Downloader(
            config: DownloadConfig(downloadDirectory: DownloadConfig.defaultDirectory),
            notifier: NoOpDownloadNotifier(),
            metricsSink: metricsSink
        )
        self.updateChecker = UpdateChecker(configURL: updateConfigURL)

        if let backupDataSource, let backupRestoreTarget, let backupPassphrase {
            self.backupOrchestrator = BackupOrchestrator(
                // A real device would use an iCloud/app-group location; a vendor cloud backend goes
                // behind the same `RemoteBackupStore` protocol in its own target.
                store: LocalFileBackupStore(
                    directory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("backups", isDirectory: true)
                ),
                dataSource: backupDataSource,
                restoreTarget: backupRestoreTarget,
                passphraseProvider: backupPassphrase
            )
        } else {
            self.backupOrchestrator = nil
        }

        // 6 — launch orchestration. Eager stays tiny; everything heavy is deferred to first frame.
        self.initializers = AppInitializers(
            eager: [StartupReportingInitializer(telemetry: sampled)],
            deferred: []
        )

        // 7 — safe mode, last.
        let safeMode = SafeMode(settings: UserDefaultsSafeModeSettingsStore())
        self.safeMode = safeMode
        if let safeModePresenter, let safeModeAuthenticator {
            safeMode.install(presenter: safeModePresenter, authenticator: safeModeAuthenticator)
        }

        // `authRepository` is accepted but unused here — a host that wired one would hang it off this
        // object and hand it to `SignInScreen`. Kept as a parameter to show where the vendor
        // implementation goes.
        _ = authRepository
    }

    /// Call from `@main`'s `init` — before any scene is created.
    public func runEagerInitialization() {
        initializers.runEager()
    }

    /// Call from the root view's `.onAppear`.
    ///
    /// Using the manual `markRendered()` rather than `observeApplicationDidBecomeActive()` keeps the
    /// measurement honest: deferred work runs when *our* first frame is up, not when the system says
    /// the app became active (which can be earlier).
    public func handleFirstFrame() {
        FirstFrame.shared.markRendered()
        initializers.runDeferred()
    }

    public func handleScenePhase(_ isBackground: Bool) {
        if isBackground {
            safeMode.onSceneBackgrounded()
        } else {
            safeMode.onSceneForegrounded()
        }
    }
}

// MARK: - Root view

#if canImport(SwiftUI)
/// The SwiftUI entry point.
///
/// Stateless on purpose, like every screen in this package: the host owns `settings`, this view
/// renders it and routes intent back into the composition root. `@State`/`@StateObject` are the
/// host's to use — a library view that owns state cannot be driven by the host's navigation stack.
@MainActor
public struct AppRootView: View {
    private let composition: AppComposition
    private let settings: UserSettings
    private let licenses: [LicenseEntry]
    private let onSettingsChange: (UserSettings) -> Void

    public init(
        composition: AppComposition,
        settings: UserSettings,
        licenses: [LicenseEntry] = [],
        onSettingsChange: @escaping (UserSettings) -> Void = { _ in }
    ) {
        self.composition = composition
        self.settings = settings
        self.licenses = licenses
        self.onSettingsChange = onSettingsChange
    }

    public var body: some View {
        NavigationStack {
            SettingsScreen(
                settings: settings,
                buildInfo: composition.buildInfo,
                onThemeChange: { mode in
                    var updated = settings
                    updated.themeMode = mode
                    onSettingsChange(updated)
                    Task { await composition.settings.setThemeMode(mode) }
                },
                onToggle: { kind, value in
                    var updated = settings
                    switch kind {
                    case .notifications:
                        updated.notificationsEnabled = value
                    case .telemetry:
                        updated.telemetryEnabled = value
                    case .dynamicColor:
                        updated.dynamicColorEnabled = value
                    default:
                        break
                    }
                    onSettingsChange(updated)
                    Task {
                        switch kind {
                        case .notifications: await composition.settings.setNotificationsEnabled(value)
                        case .telemetry: await composition.settings.setTelemetryEnabled(value)
                        case .dynamicColor: await composition.settings.setDynamicColorEnabled(value)
                        default: break
                        }
                    }
                },
                onNavigate: { kind in
                    composition.telemetry.screenView(kind.rawValue)
                }
            )
            .navigationDestination(for: SettingsRow.Kind.self) { kind in
                // Where a host would branch to `LicensesScreen`, `FeedbackScreen`, `UpdateDialog`,
                // `SignInScreen`. Kept as a switch so an unused page is a compile-time reminder
                // rather than a silently dead dependency.
                switch kind {
                case .licenses:
                    LicensesScreen(entries: licenses)
                case .feedback:
                    FeedbackScreen(onSubmit: { draft in
                        composition.telemetry.event("feedback_submit", params: ["len": "\(draft.payload.count)"])
                    })
                default:
                    EmptyView()
                }
            }
        }
        .appTheme(.standard)
        .onAppear { composition.handleFirstFrame() }
    }
}
#endif
