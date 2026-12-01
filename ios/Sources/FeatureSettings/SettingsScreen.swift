import AppKitCommon
import AppKitData
import AppKitUI
import SwiftUI

/// One row on the settings screen.
///
/// A data-driven list, not a hand-built view tree, so the row set is assertable in a unit test —
/// a settings screen is exactly the kind of thing that silently loses a toggle in a refactor.
public struct SettingsRow: Identifiable, Equatable {
    public enum Kind: String, CaseIterable, Sendable {
        case theme
        case dynamicColor
        case notifications
        case telemetry
        case privacyPolicy
        case termsOfService
        case licenses
        case feedback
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
        case .theme, .privacyPolicy, .termsOfService, .licenses, .feedback, .about: return false
        }
    }
}

public enum SettingsCatalog {
    /// Canonical row order. Mirrors the Android `:feature-settings` grouping: preference toggles
    /// first, legal second, then the cross-feature entry points.
    public static let rows: [SettingsRow] = [
        SettingsRow(kind: .theme, title: "Appearance"),
        SettingsRow(kind: .dynamicColor, title: "Follow system tint"),
        SettingsRow(kind: .notifications, title: "Notifications"),
        SettingsRow(kind: .telemetry, title: "Share usage data", subtitle: "Anonymous diagnostics"),
        SettingsRow(kind: .privacyPolicy, title: "Privacy policy"),
        SettingsRow(kind: .termsOfService, title: "Terms of service"),
        SettingsRow(kind: .licenses, title: "Open-source licenses"),
        SettingsRow(kind: .feedback, title: "Send feedback"),
        SettingsRow(kind: .about, title: "About"),
    ]

    /// Rows a host actually has a destination for. Cross-feature rows are **optional** — the same
    /// rule the Android module encodes with nullable callbacks, so a consumer can take this module
    /// without also taking `:feature-licenses`.
    public static func rows(
        showsLicenses: Bool = true,
        showsFeedback: Bool = true
    ) -> [SettingsRow] {
        rows.filter { row in
            switch row.kind {
            case .licenses: return showsLicenses
            case .feedback: return showsFeedback
            default: return true
            }
        }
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
    private let onThemeChange: (ThemeMode) -> Void
    private let onToggle: (SettingsRow.Kind, Bool) -> Void
    private let onNavigate: ((SettingsRow.Kind) -> Void)?
    private let rows: [SettingsRow]

    public init(
        settings: UserSettings,
        buildInfo: AppBuildInfo? = nil,
        rows: [SettingsRow] = SettingsCatalog.rows(),
        onThemeChange: @escaping (ThemeMode) -> Void,
        onToggle: @escaping (SettingsRow.Kind, Bool) -> Void,
        onNavigate: ((SettingsRow.Kind) -> Void)? = nil
    ) {
        self.settings = settings
        self.buildInfo = buildInfo
        self.rows = rows
        self.onThemeChange = onThemeChange
        self.onToggle = onToggle
        self.onNavigate = onNavigate
    }

    public var body: some View {
        List {
            Section("Preferences") {
                Picker(
                    "Appearance",
                    selection: Binding(
                        get: { settings.themeMode },
                        set: onThemeChange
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
            }

            if let buildInfo {
                Section("About") {
                    LabeledContent("Version", value: buildInfo.displayVersion)
                    LabeledContent("Build", value: buildInfo.formattedBuildTime())
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.surface)
        .navigationTitle("Settings")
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
