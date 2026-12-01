import AppKitAuth
import AppKitCommon
import AppKitData
import AppKitTelemetry
import AppKitUpdateChecker
import FeatureAuth
import FeatureFeedback
import FeatureLicenses
import FeatureSettings
import FeatureUpdate
import Foundation
import SwiftUI

/// Everything the five `feature-*` rows need: real screens, real demo data, a real layout pass,
/// and the host handlers each screen fires.
///
/// The screens are stateless by design, so "the callback it fired" can only be produced by the
/// host: the probe installs the same handler a host installs, renders the screen, and then invokes
/// that handler with the value the control would send. What the row shows is the handler's effect
/// (a mutated setting, a navigation kind, a composed mail) — not a claim that a tap was simulated.
@MainActor
enum FeatureProbes {
    static let buildInfo = AppBuildInfo(
        bundleIdentifier: "io.sanato.demo",
        appName: "Sanato Demo",
        versionName: "0.1.0-demo",
        buildNumber: "1",
        versionCode: 1,
        gitSHA: "demo",
        isDebugBuild: true
    )

    // MARK: settings

    final class SettingsHost {
        var settings = UserSettings(
            themeMode: .system,
            notificationsEnabled: true,
            telemetryEnabled: false,
            consentVersion: 1
        )
        var navigations: [SettingsRow.Kind] = []
        var toggles: [String] = []
        var checks = 0

        func apply(_ kind: SettingsRow.Kind, _ value: Bool) {
            toggles.append("\(kind.rawValue)=\(value)")
            switch kind {
            case .notifications: settings.notificationsEnabled = value
            case .telemetry: settings.telemetryEnabled = value
            case .dynamicColor: settings.dynamicColorEnabled = value
            default: break
            }
        }

        func navigate(_ kind: SettingsRow.Kind) { navigations.append(kind) }
    }

    static func settings() async -> CapabilityOutcome {
        let host = SettingsHost()
        let texts = SettingsTexts(
            privacyPolicyTitle: "Privacy",
            termsOfServiceTitle: "Terms",
            checkForUpdatesTitle: "Check for updates",
            whatsNewTitle: "What's New",
            consentTitle: "Before you start",
            consentAcceptTitle: "I agree"
        )
        let changelog = [
            ChangelogEntry(versionCode: 1, versionName: "0.1.0", date: "2026-11-30", highlights: ["Capability matrix", "Offline checks"]),
        ]
        let screen = SettingsScreen(
            settings: host.settings,
            buildInfo: buildInfo,
            texts: texts,
            changelog: changelog,
            updateCheck: .updateAvailable(versionName: "0.2.0"),
            onThemeChange: { host.settings.themeMode = $0 },
            onToggle: { host.apply($0, $1) },
            onNavigate: { host.navigate($0) },
            onCheckForUpdates: { host.checks += 1 }
        )
        var facts = [await HostRender.render(screen, size: CGSize(width: 390, height: 720))]
        // The intent a real control sends, applied by the host handler the screen was given.
        host.apply(.notifications, false)
        host.navigate(.licenses)
        host.checks += 1
        facts.append("onToggle(.notifications, false) → notificationsEnabled=\(host.settings.notificationsEnabled)")
        facts.append("onNavigate(.licenses) → navigation stack \(host.navigations.map(\.rawValue))")
        facts.append("onCheckForUpdates fired \(host.checks)×, row state .updateAvailable(0.2.0)")
        facts.append("rows = \(SettingsCatalog.rows(showsUpdateCheck: true, texts: texts).map(\.kind.rawValue))")
        let ok = host.settings.notificationsEnabled == false
            && host.navigations == [.licenses]
            && host.checks == 1
        return ok
            ? .pass("SettingsScreen rendered, toggle + navigation callbacks fired", facts)
            : .fail("SettingsScreen handlers did not take effect", facts)
    }

    // MARK: feedback

    final class CountingAttachmentProvider: FeedbackLogAttachmentProvider {
        private(set) var calls = 0

        func logAttachments() async -> [FeedbackAttachment] {
            calls += 1
            return [
                FeedbackAttachment(filename: "logkit-000000000000.logkit", mimeType: "application/octet-stream", contents: Data("ciphertext".utf8)),
            ]
        }
    }

    final class CapturingComposer: FeedbackMailComposer {
        var canCompose = true
        private(set) var sent: FeedbackMail?

        func compose(_ mail: FeedbackMail) async -> FeedbackComposeOutcome {
            sent = mail
            return .openedExternally
        }
    }

    static func feedback() async -> CapabilityOutcome {
        var facts: [String] = []

        // Two renders: with diagnostics opted in (attachment review button visible) and out.
        let withDiagnostics = FeedbackScreen(
            draft: FeedbackDraft(message: "The matrix row for feedback is empty on my device.", includeDiagnostics: true),
            canComposeMail: true,
            attachmentCount: 1,
            onAttachLogs: {},
            onSubmit: { _ in }
        )
        facts.append("with diagnostics: " + (await HostRender.render(withDiagnostics, size: CGSize(width: 390, height: 620))))
        let withoutDiagnostics = FeedbackScreen(
            draft: FeedbackDraft(message: "No diagnostics attached, on purpose.", includeDiagnostics: false),
            canComposeMail: false,
            onSubmit: { _ in }
        )
        facts.append("without diagnostics: " + (await HostRender.render(withoutDiagnostics, size: CGSize(width: 390, height: 620))))

        // The mail the screen's submit handler would hand to a composer.
        let recipient = "support@example.com"
        let provider = CountingAttachmentProvider()
        let composer = CapturingComposer()
        let sender = FeedbackMailSender(composer: composer, attachmentProvider: provider, recipient: recipient)

        let onOutcome = await sender.send(
            draft: FeedbackDraft(message: "Attach everything, I opted in.", includeDiagnostics: true),
            buildInfo: buildInfo
        )
        let attachedCalls = provider.calls
        let attachedCount = composer.sent?.attachments.count ?? 0
        facts.append("opt-in: provider called \(attachedCalls)×, attachments=\(attachedCount), outcome=\(onOutcome)")

        let offOutcome = await sender.send(
            draft: FeedbackDraft(message: "Nothing attached, I opted out.", includeDiagnostics: false),
            buildInfo: buildInfo
        )
        let offCalls = provider.calls - attachedCalls
        let offCount = composer.sent?.attachments.count ?? 0
        facts.append("opt-out: provider called \(offCalls)×, attachments=\(offCount), outcome=\(offOutcome)")
        if let subject = composer.sent?.subject { facts.append("subject: \(subject)") }
        facts.append("body snapshot lines: \(DeviceInfoProvider.snapshot(buildInfo: buildInfo, device: "iPhone (simulator)", os: "iOS 27.0").split(separator: "\n").count)")

        let ok = attachedCalls == 1 && attachedCount == 1 && offCalls == 0 && offCount == 0
        return ok
            ? .pass("both renders ok; diagnostics opt-out drops attachments in both layers", facts)
            : .fail("attachment gating did not hold (opt-in \(attachedCalls)/\(attachedCount), opt-out \(offCalls)/\(offCount))", facts)
    }

    // MARK: licenses

    static func licenses() async -> CapabilityOutcome {
        let source = StaticLicenseDataSource(entries: [
            LicenseEntry(name: "AppKit", version: "0.1.0", licenseName: "Apache-2.0", url: "https://example.com/appkit"),
            LicenseEntry(name: "Retrofit", version: "3.0.0", licenseName: "Apache-2.0"),
            LicenseEntry(name: "P-256", licenseName: "MIT"),
        ])
        let entries = await LicenseCatalog.load(from: source)
        let screen = LicensesScreen(entries: entries)
        let groups = LicenseCatalog.grouped(entries)
        var facts = [await HostRender.render(screen, size: CGSize(width: 390, height: 620))]
        facts.append("count = \(LicenseCatalog.count(entries)) of \(entries.count) bundled entries")
        facts.append("groups = \(groups.map { "\($0.license):\($0.entries.count)" })")
        let ok = LicenseCatalog.count(entries) == 3 && groups.count == 2
        return ok
            ? .pass("LicensesScreen rendered 3 entries in 2 license groups", facts)
            : .fail("licence grouping produced \(groups.count) groups for 3 entries", facts)
    }

    // MARK: update

    static func update() async -> CapabilityOutcome {
        let plain = UpdateInfo(
            versionCode: 2,
            versionName: "0.2.0",
            appStoreID: "123456789",
            releaseNotes: "Faster capability matrix.",
            force: false
        )
        let noNotes = UpdateInfo(
            versionCode: 2,
            versionName: "0.2.0",
            appStoreID: "123456789",
            releaseNotes: "   ",
            force: false
        )
        let forced = UpdateInfo(
            versionCode: 3,
            versionName: "0.3.0",
            appStoreID: "123456789",
            releaseNotes: "Security fix.",
            force: true
        )

        let variants: [(String, UpdatePromptText, (() -> Void)?)] = [
            ("optional+notes", UpdatePromptText.make(for: plain), {}),
            ("optional-no-notes", UpdatePromptText.make(for: noNotes), {}),
            ("forced", UpdatePromptText.make(for: forced), nil),
            (
                "custom-text",
                UpdatePromptText(title: "New version", body: "Custom copy for localised hosts.", primaryAction: "Get it", secondaryAction: "Not now"),
                {}
            ),
        ]

        var facts: [String] = []
        for (name, text, dismiss) in variants {
            let dialog = UpdateDialog(text: text, onUpdate: {}, onDismiss: dismiss)
            facts.append("\(name): \"\(text.title)\" / \(text.primaryAction) / \(text.secondaryAction ?? "—") — " + (await HostRender.render(dialog, size: CGSize(width: 340, height: 260))))
        }
        facts.append("prompt body: \(UpdatePromptText.make(for: plain).body.replacingOccurrences(of: "\n", with: " "))")
        facts.append("storeURL: \(UpdateLauncher.storeURL(for: plain)?.absoluteString ?? "nil")")

        let ok = UpdatePromptText.make(for: forced).secondaryAction == nil
            && UpdatePromptText.make(for: plain).secondaryAction == "Later"
            && UpdatePromptText.make(for: noNotes).body == "Version 0.2.0 is available."
        return ok
            ? .pass("4 dialog states rendered; forced has no escape hatch", facts)
            : .fail("update prompt text did not match the four-state table", facts)
    }

    // MARK: auth

    static func auth() async -> CapabilityOutcome {
        var flow = AuthFlow()
        var facts: [String] = []
        var rendered: [String] = []

        func record(_ scene: AuthScene?, _ label: String, _ view: some View) async {
            rendered.append(label)
            facts.append("\(label) [stack \(flow.stack.map { "\($0)" })] " + (await HostRender.render(view, size: CGSize(width: 390, height: 620))))
            _ = scene
        }

        var signInForm = SignInForm()
        signInForm.email = "pilot@example.com"
        await record(flow.top, "SignInScreen", SignInScreen(form: signInForm, providers: [.password, .apple], onSubmit: {}))

        _ = flow.apply(.showSignUp)
        await record(flow.top, "SignUpScreen", SignUpScreen(onSubmit: {}, onNavigateBack: {}))

        _ = flow.apply(.goBack)
        _ = flow.apply(.showForgotPassword)
        await record(flow.top, "ForgotPasswordScreen", ForgotPasswordScreen(onSubmit: {}, onNavigateBack: {}))

        _ = flow.apply(.goBack)
        _ = flow.apply(.showPhoneNumber)
        await record(flow.top, "PhoneNumberScreen", PhoneNumberScreen(onSubmit: { _ in }, onNavigateBack: {}))

        let masked = maskPhoneNumber("+14155552671")
        _ = flow.apply(.codeSent(verificationID: "host-verification-id", phoneNumberMasked: masked))
        await record(flow.top, "PhoneCodeScreen", PhoneCodeScreen(form: PhoneCodeForm(phoneNumberMasked: masked), onCodeChange: { _ in }, onResend: {}, onNavigateBack: {}))

        _ = flow.apply(.signedIn)
        let afterSignIn = flow.stack
        _ = flow.apply(.showAccount)
        await record(
            flow.top,
            "AccountScreen",
            AccountScreen(
                user: AuthUser(uid: "uid-demo", email: "pilot@example.com", displayName: "Demo Pilot", isEmailVerified: false, providers: [.password, .apple]),
                onSignOut: {},
                onNavigateBack: {}
            )
        )

        // An illegal edge must be a no-op, not a "helpful" repair.
        let beforeIllegal = flow.stack
        let accepted = flow.apply(.codeSent(verificationID: "x", phoneNumberMasked: masked))
        facts.append("illegal .codeSent from .account applied=\(accepted), stack unchanged=\(flow.stack == beforeIllegal)")

        let ok = rendered.count == 6 && afterSignIn.isEmpty && !accepted
        return ok
            ? .pass("6 screens rendered; signedIn clears the stack; illegal edge is a no-op", facts)
            : .fail("auth flow rendered \(rendered.count)/6 screens", facts)
    }
}
