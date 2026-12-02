import AppKitCommon
import AppKitData
import AppKitUI
import SwiftUI

/// `AppKitUI` on display: the theme tokens, the spacing scale, typography and the four state
/// views. Everything the components module owns is visible here in one screenshot.
struct ComponentsTab: View {
    @State private var themeMode: ThemeMode = .system
    @State private var retryCount = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: AppSpacing.l.value) {
                    appearance
                    palette
                    spacing
                    typography
                    states
                }
                .padding(AppSpacing.l.value)
                .padding(.bottom, DemoChrome.tabBarClearance)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Components")
            .preferredColorScheme(colorScheme)
        }
    }

    private var colorScheme: ColorScheme? {
        switch themeMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    // MARK: - Sections

    private var appearance: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s.value) {
            Text("Appearance").font(.headline)
            Picker("Appearance", selection: $themeMode) {
                ForEach(ThemeMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue.capitalized).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Text("ThemeMode is the SDK's own value from AppKitData; the host applies it. The library views never read it — they take colours from the environment.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .demoCard()
    }

    private var palette: some View {
        let theme = AppTheme.standard
        return VStack(alignment: .leading, spacing: AppSpacing.s.value) {
            DemoSectionHeader(title: "AppTheme tokens", trailing: "radius \(Int(theme.cornerRadius))")
            ForEach(
                [
                    ("accent", theme.accent),
                    ("danger", theme.danger),
                    ("success", theme.success),
                    ("warning", theme.warning),
                    ("surface", theme.surface),
                    ("onSurface", theme.onSurface),
                    ("onSurfaceMuted", theme.onSurfaceMuted),
                ],
                id: \.0
            ) { name, color in
                HStack(spacing: AppSpacing.s.value) {
                    RoundedRectangle(cornerRadius: AppSpacing.xxs.value)
                        .fill(color)
                        .frame(width: 44, height: 22)
                        .overlay(RoundedRectangle(cornerRadius: 2).stroke(.secondary.opacity(0.3)))
                    Text(name).font(.caption.monospaced())
                    Spacer()
                }
            }
        }
        .demoCard()
    }

    private var spacing: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs.value) {
            DemoSectionHeader(title: "AppSpacing", trailing: "\(AppSpacing.allCases.count) steps")
            ForEach(AppSpacing.allCases, id: \.self) { step in
                HStack(spacing: AppSpacing.s.value) {
                    Text("\(step)")
                        .font(.caption.monospaced())
                        .frame(width: 44, alignment: .leading)
                    Rectangle()
                        .fill(DemoChrome.accent)
                        .frame(width: step.value, height: 10)
                    Text("\(Int(step.value))pt")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .demoCard()
    }

    private var typography: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xxs.value) {
            DemoSectionHeader(title: "Typography", trailing: "system")
            Text("Large title").font(.largeTitle)
            Text("Title 2").font(.title2)
            Text("Headline").font(.headline)
            Text("Body copy the demo uses for its prose.").font(.body)
            Text("Caption").font(.caption).foregroundStyle(.secondary)
            Text("monospaced detail").font(.caption.monospaced())
        }
        .demoCard()
    }

    private var states: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s.value) {
            DemoSectionHeader(title: "Four state views", trailing: "UiState → presentation")
            StateContent(state: UiState<String>(isLoading: true), emptyTitle: "Nothing") {
                EmptyView()
            }
            .frame(height: 96)

            StateContent(state: UiState<String>(), emptyTitle: "No documents", emptyMessage: "Scan a document to see it here.") {
                EmptyView()
            }
            .frame(height: 120)

            StateContent(
                state: UiState<String>(error: ComponentError.offline),
                emptyTitle: "No documents",
                onRetry: { retryCount += 1 }
            ) {
                EmptyView()
            }
            .frame(height: 120)

            StateContent(state: UiState<String>.success("payload"), emptyTitle: "No documents") {
                Label("Content rendered", systemImage: "checkmark.seal")
            }
            .frame(height: 96)

            if retryCount > 0 {
                Text("onRetry fired \(retryCount)×")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .demoCard()
    }
}

enum ComponentError: LocalizedError {
    case offline

    var errorDescription: String? { "offline (demo)" }
}
