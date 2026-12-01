import AppKitCommon
import AppKitData
import AppKitUI
import AppKitUpdateChecker
import FeatureSettings
import SwiftUI

/// `FeatureSettings` with real state, so "changed a toggle → the value survives in the UI" is
/// visible rather than asserted.
struct SettingsDemo: View {
    @State private var settings = UserSettings()
    @State private var updateCheck: UpdateCheckState = .idle

    private let texts = SettingsTexts(
        privacyPolicyTitle: "Privacy",
        termsOfServiceTitle: "Terms",
        checkForUpdatesTitle: "Check for updates",
        whatsNewTitle: "What's New",
        consentTitle: "Before you start",
        consentAcceptTitle: "I agree"
    )

    var body: some View {
        NavigationStack {
            SettingsScreen(
                settings: settings,
                buildInfo: AppBuildInfo(
                    bundleIdentifier: "io.sanato.demo",
                    appName: "Sanato Demo",
                    versionName: "0.1.0-demo",
                    buildNumber: "1",
                    versionCode: 1,
                    gitSHA: "demo",
                    isDebugBuild: true
                ),
                texts: texts,
                updateCheck: updateCheck,
                onThemeChange: { settings.themeMode = $0 },
                onToggle: { kind, value in
                    switch kind {
                    case .notifications: settings.notificationsEnabled = value
                    case .telemetry: settings.telemetryEnabled = value
                    case .dynamicColor: settings.dynamicColorEnabled = value
                    default: break
                    }
                },
                onNavigate: { _ in },
                onCheckForUpdates: { runUpdateCheck() }
            )
            .navigationTitle("Settings")
        }
    }

    /// Exercises the once-a-day throttle plus `UpdateCheckState` mapping — the two pieces the row
    /// relies on. The real `UpdateChecker` needs a config URL; here the decision logic is what is
    /// being demoed, so the states are driven explicitly after consulting `AutoCheckPolicy`.
    private func runUpdateCheck() {
        let policy = AutoCheckPolicy(store: InMemoryAutoCheckStore())
        guard policy.shouldAutoCheck() else {
            updateCheck = .failed("Throttled: already checked today")
            return
        }
        policy.markChecked()
        updateCheck = .checking
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            updateCheck = .updateAvailable(versionName: "0.2.0")
        }
    }
}
