import AppKitUI
import SwiftUI

/// The "What's New" sheet.
///
/// Stateless: the host decides whether to present it (`ChangelogCatalog.decision`) and what to record
/// afterwards, and passes the entry in. `entry == .hidden` (i.e. no entry) renders nothing — a caller
/// that forgot to gate it must not get an empty sheet.
public struct WhatsNewSheet: View {
    @Environment(\.appTheme) private var theme

    private let entry: ChangelogEntry?
    private let texts: SettingsTexts
    private let onDismiss: () -> Void

    public init(
        entry: ChangelogEntry?,
        texts: SettingsTexts = .default,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.entry = entry
        self.texts = texts
        self.onDismiss = onDismiss
    }

    public var body: some View {
        if let entry {
            VStack(alignment: .leading, spacing: AppSpacing.m.value) {
                Text(texts.whatsNewTitle)
                    .font(.title3.weight(.semibold))
                Text("Version \(entry.versionName)")
                    .font(.footnote)
                    .foregroundStyle(theme.onSurfaceMuted)

                ForEach(Array(entry.highlights.enumerated()), id: \.offset) { _, highlight in
                    Text("• \(highlight)")
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button("Done", action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(AppSpacing.l.value)
            .navigationTitle(texts.whatsNewTitle)
        }
    }
}
