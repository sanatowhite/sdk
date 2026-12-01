import AppKitAuth
import AppKitCommon
import AppKitData
import AppKitTelemetry
import AppKitUI
import AppKitUpdateChecker
import FeatureAuth
import FeatureFeedback
import FeatureLicenses
import FeatureSettings
import FeatureUpdate
import SwiftUI

/// The five real `Feature*` screens, driven by host state.
///
/// Nothing here is a mock: each pane renders the shipped screen, owns the state the screen asks
/// for, and shows what the screen's callbacks did.
struct ScreensTab: View {
    enum Screen: String, CaseIterable, Identifiable {
        case settings = "Settings"
        case feedback = "Feedback"
        case licenses = "Licenses"
        case update = "Update"
        case auth = "Auth"

        var id: String { rawValue }
    }

    @State private var selection: Screen = .settings

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Screen", selection: $selection) {
                    ForEach(Screen.allCases) { screen in
                        Text(screen.rawValue).tag(screen)
                    }
                }
                .pickerStyle(.segmented)
                .padding(AppSpacing.m.value)

                Divider()

                switch selection {
                case .settings: SettingsPane()
                case .feedback: FeedbackPane()
                case .licenses: LicensesPane()
                case .update: UpdatePane()
                case .auth: AuthPane()
                }
            }
            .navigationTitle("Screens")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - Settings

private struct SettingsPane: View {
    @State private var settings = UserSettings(notificationsEnabled: true, telemetryEnabled: true, consentVersion: 1)
    @State private var updateCheck: UpdateCheckState = .idle
    @State private var lastCallback = "no callback yet"
    @State private var path: [SettingsRow.Kind] = []

    private let buildInfo = FeatureProbes.buildInfo
    private let texts = SettingsTexts(
        privacyPolicyTitle: "Privacy",
        termsOfServiceTitle: "Terms",
        checkForUpdatesTitle: "Check for updates",
        whatsNewTitle: "What's New",
        privacyPolicyMarkdown: "# Privacy\n\nThis demo collects nothing.",
        consentTitle: "Before you start",
        consentAcceptTitle: "I agree"
    )
    private let changelog = [
        ChangelogEntry(versionCode: 1, versionName: "0.1.0-demo", date: "2026-11-30", highlights: ["Capability matrix", "Offline checks"]),
    ]

    var body: some View {
        SettingsScreen(
            settings: settings,
            buildInfo: buildInfo,
            texts: texts,
            changelog: changelog,
            updateCheck: updateCheck,
            onThemeChange: { mode in
                settings.themeMode = mode
                lastCallback = "onThemeChange(.\(mode.rawValue))"
            },
            onToggle: { kind, value in
                switch kind {
                case .notifications: settings.notificationsEnabled = value
                case .telemetry: settings.telemetryEnabled = value
                case .dynamicColor: settings.dynamicColorEnabled = value
                default: break
                }
                lastCallback = "onToggle(.\(kind.rawValue), \(value))"
            },
            onNavigate: { kind in
                lastCallback = "onNavigate(.\(kind.rawValue))"
                path.append(kind)
            },
            onCheckForUpdates: { runUpdateCheck() }
        )
        .navigationDestination(for: SettingsRow.Kind.self) { kind in
            switch kind {
            case .privacyPolicy:
                LegalDocumentScreen(title: texts.privacyPolicyTitle, markdown: texts.privacyPolicyMarkdown)
            case .termsOfService:
                LegalDocumentScreen(title: texts.termsOfServiceTitle, markdown: texts.termsOfServiceMarkdown)
            case .about:
                VStack(alignment: .leading, spacing: AppSpacing.s.value) {
                    DemoFactRow(key: "App", value: buildInfo.displayVersion)
                    DemoFactRow(key: "Bundle", value: buildInfo.bundleIdentifier)
                    DemoFactRow(key: "Debug", value: "\(buildInfo.isDebugBuild)")
                    Spacer()
                }
                .padding(AppSpacing.l.value)
            default:
                Text("No destination for .\(kind.rawValue) in this demo")
                    .font(.caption.monospaced())
                    .padding(AppSpacing.l.value)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text(lastCallback)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(AppSpacing.s.value)
                .background(.bar)
        }
    }

    /// `FeatureSettings` deliberately does not know `UpdateChecker`; the host maps the result.
    private func runUpdateCheck() {
        updateCheck = .checking
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            updateCheck = .updateAvailable(versionName: "0.2.0")
            lastCallback = "onCheckForUpdates → .updateAvailable(0.2.0)"
        }
    }
}

// MARK: - Feedback

private struct FeedbackPane: View {
    private final class PreviewComposer: FeedbackMailComposer {
        var canCompose = true
        private(set) var last: FeedbackMail?

        func compose(_ mail: FeedbackMail) async -> FeedbackComposeOutcome {
            last = mail
            return .openedExternally
        }
    }

    @State private var draft = FeedbackDraft(message: "The matrix row for net is empty on my device.")
    @State private var attachmentCount = 0
    @State private var result = "nothing sent yet"
    @State private var composer = PreviewComposer()
    @State private var provider = DemoAttachmentProvider()

    var body: some View {
        VStack(spacing: 0) {
            FeedbackScreen(
                draft: draft,
                canComposeMail: composer.canCompose,
                attachmentCount: attachmentCount,
                telemetry: NoOpTelemetry.shared,
                onDraftChange: { draft = $0 },
                onAttachLogs: {
                    Task {
                        let attachments = await provider.logAttachments()
                        attachmentCount = attachments.count
                        result = "attached \(attachments.count) file(s) from the demo provider"
                    }
                },
                onSubmit: { submitted in
                    Task { await send(submitted) }
                }
            )
            Text(result)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(AppSpacing.s.value)
                .background(.bar)
        }
    }

    private func send(_ submitted: FeedbackDraft) async {
        let sender = FeedbackMailSender(
            composer: composer,
            attachmentProvider: provider,
            recipient: "support@example.com"
        )
        let outcome = await sender.send(draft: submitted, buildInfo: FeatureProbes.buildInfo)
        if let mail = composer.last {
            result = "\(outcome) · subject \"\(mail.subject)\" · \(mail.body.count) chars · \(mail.attachments.count) attachment(s)"
        } else {
            result = "\(outcome) · no mail composed"
        }
    }
}

private final class DemoAttachmentProvider: FeedbackLogAttachmentProvider {
    func logAttachments() async -> [FeedbackAttachment] {
        [
            FeedbackAttachment(
                filename: "logkit-000000000000-demo.logkit",
                mimeType: "application/octet-stream",
                contents: Data("not a real archive — the demo has no private key".utf8)
            ),
        ]
    }
}

// MARK: - Licenses

private struct LicensesPane: View {
    private let entries: [LicenseEntry] = [
        LicenseEntry(name: "AppKit", version: "0.1.0", licenseName: "Apache-2.0", url: "https://example.com/appkit"),
        LicenseEntry(name: "Retrofit", version: "3.0.0", licenseName: "Apache-2.0"),
        LicenseEntry(name: "P-256", licenseName: "MIT"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            LicensesScreen(entries: entries)
            Text("\(LicenseCatalog.count(entries)) components · \(LicenseCatalog.grouped(entries).count) licences")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(AppSpacing.s.value)
                .background(.bar)
        }
    }
}

// MARK: - Update

private struct UpdatePane: View {
    @State private var lastAction = "no action yet"

    private var plain: UpdateInfo {
        UpdateInfo(versionCode: 2, versionName: "0.2.0", appStoreID: "123456789", releaseNotes: "Faster capability matrix.", force: false)
    }

    private var noNotes: UpdateInfo {
        UpdateInfo(versionCode: 2, versionName: "0.2.0", appStoreID: "123456789", releaseNotes: "   ", force: false)
    }

    private var forced: UpdateInfo {
        UpdateInfo(versionCode: 3, versionName: "0.3.0", appStoreID: "123456789", releaseNotes: "Security fix.", force: true)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: AppSpacing.l.value) {
                labeled("optional update, with notes") {
                    UpdateDialog(info: plain, onUpdate: { lastAction = "update 0.2.0 → \(UpdateLauncher.storeURL(for: plain)?.absoluteString ?? "no store URL")" }, onDismiss: { lastAction = "later on 0.2.0" })
                }
                labeled("optional update, blank notes") {
                    UpdateDialog(info: noNotes, onUpdate: { lastAction = "update 0.2.0 (no notes)" }, onDismiss: { lastAction = "later" })
                }
                labeled("forced update — no secondary action") {
                    UpdateDialog(info: forced, onUpdate: { lastAction = "update 0.3.0 (forced)" })
                }
                labeled("custom copy (UpdateDialog(text:))") {
                    UpdateDialog(
                        text: UpdatePromptText(
                            title: "New version",
                            body: "Custom copy for localised hosts.",
                            primaryAction: "Get it",
                            secondaryAction: "Not now"
                        ),
                        onUpdate: { lastAction = "custom primary" },
                        onDismiss: { lastAction = "custom secondary" }
                    )
                }
                Text(lastAction)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(AppSpacing.l.value)
        }
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.s.value) {
            DemoSectionHeader(title: title)
            content()
        }
    }
}

// MARK: - Auth

private struct AuthPane: View {
    @State private var flow = AuthFlow()
    @State private var form = SignInForm()
    @State private var message: String?
    @State private var passwordVisible = false

    var body: some View {
        VStack(spacing: 0) {
            screen
            Divider()
            devBar
        }
    }

    @ViewBuilder
    private var screen: some View {
        switch flow.top {
        case .signIn, .none:
            SignInScreen(
                form: form,
                errorMessage: message,
                providers: [.password, .google, .apple],
                passwordVisible: passwordVisible,
                onFormChange: { form = $0 },
                onSwitchMode: { mode in
                    if mode == .signUp { _ = flow.apply(.showSignUp) }
                },
                onTogglePasswordVisibility: { passwordVisible.toggle() },
                onProviderTap: { message = "Provider \($0.rawValue) is not configured in the demo" },
                onNavigateToForgotPassword: { _ = flow.apply(.showForgotPassword) },
                onNavigateToPhone: { _ = flow.apply(.showPhoneNumber) },
                onSubmit: {
                    if form.email.isEmpty {
                        message = AuthErrorMessages.text(for: .invalidEmail)
                    } else {
                        message = nil
                        _ = flow.apply(.signedIn)
                    }
                }
            )
        case .signUp:
            SignUpScreen(
                form: SignUpForm(email: form.email),
                passwordVisible: passwordVisible,
                errorMessage: message,
                onFormChange: { _ in },
                onTogglePasswordVisibility: { passwordVisible.toggle() },
                onSubmit: {
                    _ = flow.apply(.signedIn)
                    message = nil
                },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .forgotPassword:
            ForgotPasswordScreen(
                form: ForgotPasswordForm(email: form.email),
                onFormChange: { _ in },
                onSubmit: { message = "Reset link sent (demo)" },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .phoneNumber:
            PhoneNumberScreen(
                form: PhoneNumberForm(phoneNumber: "+14155552671"),
                onFormChange: { _ in },
                onSubmit: { e164 in
                    let masked = maskPhoneNumber(e164)
                    _ = flow.apply(.codeSent(verificationID: "host-verification-id", phoneNumberMasked: masked))
                },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case let .phoneCode(_, masked):
            PhoneCodeScreen(
                form: PhoneCodeForm(phoneNumberMasked: masked, code: "", resendSecondsRemaining: 42),
                onCodeChange: { _ in },
                onResend: { message = "Code re-sent (demo)" },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .account:
            AccountScreen(
                user: AuthUser(uid: "uid-demo", email: "pilot@example.com", displayName: "Demo Pilot", isEmailVerified: false, providers: [.password, .apple]),
                onSignOut: { _ = flow.apply(.signedOut) },
                onNavigateBack: { _ = flow.apply(.dismissAccount) }
            )
        }
    }

    private var devBar: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs.value) {
            Text("stack: \(flow.stack.map { "\($0)" }.joined(separator: " → "))")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            HStack(spacing: AppSpacing.xs.value) {
                Button("Sign up") { _ = flow.apply(.showSignUp) }
                Button("Forgot") { _ = flow.apply(.showForgotPassword) }
                Button("Phone") { _ = flow.apply(.showPhoneNumber) }
                Button("Account") { _ = flow.apply(.showAccount) }
                Button("Back") { _ = flow.apply(.goBack) }
            }
            .font(.caption2)
            .buttonStyle(.bordered)
            .tint(DemoChrome.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AppSpacing.m.value)
        .background(.bar)
    }
}
