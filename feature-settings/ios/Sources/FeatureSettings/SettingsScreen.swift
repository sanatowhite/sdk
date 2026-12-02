import AppKitCommon
import AppKitData
import AppKitUI
import SwiftUI

/// One row on the settings screen.
///
/// A data-driven list, not a hand-built view tree, so the row set is assertable in a unit test —
/// a settings screen is exactly the kind of thing that silently loses a toggle in a refactor.
public struct SettingsRow: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case theme
        case dynamicColor
        case notifications
        case telemetry
        case privacyPolicy
        case termsOfService
        case licenses
        case feedback
        case checkForUpdates
        case about
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let subtitle: String?

    public init(kind: Kind, title: String, subtitle: String? = nil) {
        self.id = kind.rawValue
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
    }

    public var isToggle: Bool {
        switch kind {
        case .dynamicColor, .notifications, .telemetry: return true
        case .theme, .privacyPolicy, .termsOfService, .licenses, .feedback, .checkForUpdates, .about:
            return false
        }
    }
}

public enum SettingsCatalog {
    /// Canonical row order. Mirrors the Android `:feature-settings` grouping: preference toggles
    /// first, legal second, then the cross-feature entry points.
    ///
    /// Titles for the two legal rows and the update row come from `SettingsTexts` because they are the
    /// labels of documents/behaviour the host owns; hardcoding them here would force an override to
    /// patch the catalog.
    public static let rows: [SettingsRow] = makeRows(texts: .default)

    /// Rows a host actually has a destination for. Cross-feature rows are **optional** — the same
    /// rule the Android module encodes with nullable callbacks, so a consumer can take this module
    /// without also taking `:feature-licenses` or `:feature-feedback`.
    ///
    /// `showsUpdateCheck` follows the same rule: the update row needs an `UpdateChecker`, which lives in
    /// another module, so a host without one passes `false` and the row simply is not there.
    public static func rows(
        showsLicenses: Bool = true,
        showsFeedback: Bool = true,
        showsUpdateCheck: Bool = true,
        texts: SettingsTexts = .default
    ) -> [SettingsRow] {
        makeRows(texts: texts).filter { row in
            switch row.kind {
            case .licenses: return showsLicenses
            case .feedback: return showsFeedback
            case .checkForUpdates: return showsUpdateCheck
            default: return true
            }
        }
    }

    private static func makeRows(texts: SettingsTexts) -> [SettingsRow] {
        [
            SettingsRow(kind: .theme, title: "Appearance"),
            SettingsRow(kind: .dynamicColor, title: "Follow system tint"),
            SettingsRow(kind: .notifications, title: "Notifications"),
            SettingsRow(kind: .telemetry, title: "Share usage data", subtitle: "Anonymous diagnostics · can be turned off any time"),
            SettingsRow(kind: .privacyPolicy, title: texts.privacyPolicyTitle),
            SettingsRow(kind: .termsOfService, title: texts.termsOfServiceTitle),
            SettingsRow(kind: .licenses, title: "Open-source licenses"),
            SettingsRow(kind: .feedback, title: "Send feedback"),
            SettingsRow(kind: .checkForUpdates, title: texts.checkForUpdatesTitle),
            SettingsRow(kind: .about, title: "About"),
        ]
    }
}

/// The settings page.
///
/// Stateless: every value comes in, every change goes out. There is no "Route" counterpart as on
/// Android — SwiftUI's `@Observable`/`@StateObject` already lives in the host, and duplicating that
/// split here would just add a wrapper type.
public struct SettingsScreen: View {
    @Environment(\.appTheme) private var theme

    private let settings: UserSettings
    private let buildInfo: AppBuildInfo?
    private let changelog: [ChangelogEntry]
    private let updateCheck: UpdateCheckState
    private let texts: SettingsTexts
    private let rows: [SettingsRow]
    private let onThemeChange: (ThemeMode) -> Void
    private let onToggle: (SettingsRow.Kind, Bool) -> Void
    private let onNavigate: ((SettingsRow.Kind) -> Void)?
    private let onCheckForUpdates: (() -> Void)?

    public init(
        settings: UserSettings,
        buildInfo: AppBuildInfo? = nil,
        rows: [SettingsRow]? = nil,
        texts: SettingsTexts = .default,
        changelog: [ChangelogEntry] = [],
        updateCheck: UpdateCheckState = .idle,
        onThemeChange: @escaping (ThemeMode) -> Void,
        onToggle: @escaping (SettingsRow.Kind, Bool) -> Void,
        onNavigate: ((SettingsRow.Kind) -> Void)? = nil,
        onCheckForUpdates: (() -> Void)? = nil
    ) {
        self.settings = settings
        self.buildInfo = buildInfo
        self.texts = texts
        self.changelog = changelog
        self.updateCheck = updateCheck
        self.rows = rows ?? SettingsCatalog.rows(
            showsUpdateCheck: onCheckForUpdates != nil,
            texts: texts
        )
        self.onThemeChange = onThemeChange
        self.onToggle = onToggle
        self.onNavigate = onNavigate
        self.onCheckForUpdates = onCheckForUpdates
    }

    private var updateRowModel: UpdateCheckRowModel {
        UpdateCheckRowModel(state: updateCheck, texts: texts)
    }

    public var body: some View {
        List {
            Section("Preferences") {
                Picker(
                    "Appearance",
                    // The `set:` closure is written out rather than handing `onThemeChange` over
                    // directly: `Binding.init(get:set:)` takes `@isolated(any) @Sendable`
                    // closures, and passing a stored non-`Sendable` function value made the
                    // compiler warn about an implicit conversion (Swift 6 mode only — the
                    // behaviour is identical). The literal inherits `body`'s main-actor
                    // isolation, which is where the host's callback already runs.
                    selection: Binding(
                        get: { settings.themeMode },
                        set: { mode in onThemeChange(mode) }
                    )
                ) {
                    Text("System").tag(ThemeMode.system)
                    Text("Light").tag(ThemeMode.light)
                    Text("Dark").tag(ThemeMode.dark)
                }

                if rows.contains(where: { $0.kind == .dynamicColor }) {
                    Toggle("Follow system tint", isOn: toggleBinding(.dynamicColor, settings.dynamicColorEnabled))
                }
                if rows.contains(where: { $0.kind == .notifications }) {
                    Toggle("Notifications", isOn: toggleBinding(.notifications, settings.notificationsEnabled))
                }
                if rows.contains(where: { $0.kind == .telemetry }) {
                    Toggle("Share usage data", isOn: toggleBinding(.telemetry, settings.telemetryEnabled))
                }
            }

            Section("Legal") {
                ForEach(rows.filter { $0.kind == .privacyPolicy || $0.kind == .termsOfService }) { row in
                    navigationRow(row)
                }
            }

            Section("More") {
                ForEach(rows.filter { [.licenses, .feedback, .about].contains($0.kind) }) { row in
                    navigationRow(row)
                }
                if rows.contains(where: { $0.kind == .checkForUpdates }) {
                    updateCheckRow
                }
            }

            if let buildInfo {
                Section("About") {
                    LabeledContent("Version", value: buildInfo.displayVersion)
                    LabeledContent("Build", value: buildInfo.formattedBuildTime())
                }
            }

            if !changelog.isEmpty {
                Section(texts.whatsNewTitle) {
                    ForEach(ChangelogCatalog.entries(newerThan: -1, in: changelog)) { entry in
                        VStack(alignment: .leading, spacing: AppSpacing.xxs.value) {
                            Text("\(entry.versionName) · \(entry.date)")
                                .font(.subheadline)
                            ForEach(Array(entry.highlights.enumerated()), id: \.offset) { _, highlight in
                                Text("• \(highlight)")
                                    .font(.footnote)
                                    .foregroundStyle(theme.onSurfaceMuted)
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.surface)
        .navigationTitle("Settings")
    }

    /// The row is a **manual** check (`UpdateCheckTrigger.manual`), so the host must call
    /// `UpdateChecker.check()` directly here — never through `shouldAutoCheck()`. See
    /// `UpdateCheckTrigger` for why wiring it the automatic way turns the button into a no-op.
    private var updateCheckRow: some View {
        let model = updateRowModel
        return Button {
            onCheckForUpdates?()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: AppSpacing.xxs.value) {
                    Text(model.title)
                    if let subtitle = model.subtitle {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(model.isFailure ? theme.danger : theme.onSurfaceMuted)
                    }
                }
                Spacer(minLength: 0)
                if model.isBusy { ProgressView().controlSize(.small) }
            }
        }
        .disabled(!model.isEnabled || onCheckForUpdates == nil)
    }

    private func toggleBinding(_ kind: SettingsRow.Kind, _ value: Bool) -> Binding<Bool> {
        Binding(get: { value }, set: { onToggle(kind, $0) })
    }

    private func navigationRow(_ row: SettingsRow) -> some View {
        Button {
            onNavigate?(row.kind)
        } label: {
            VStack(alignment: .leading, spacing: AppSpacing.xxs.value) {
                Text(row.title)
                if let subtitle = row.subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(onNavigate == nil)
    }
}
