import AppKitUI
import SwiftUI

/// The demo's one visual language.
///
/// Everything in this app is built from these five pieces and nothing else, so that the Android
/// mirror can be reviewed side by side: one accent, `AppSpacing` for every inset, one card shape,
/// one badge, one section header. If a screen needs an inset it asks for a spacing token; if it
/// needs a surface it uses `demoCard()`. No screen invents its own padding or radius.
enum DemoChrome {
    /// One accent for the whole app (buttons, selection, the matrix's primary action).
    static let accent = Color.blue
    /// One corner radius for every card face. `AppTheme.standard.cornerRadius` is the SDK's own
    /// token, so the demo does not invent a second number.
    static let cardRadius = AppTheme.standard.cornerRadius
    /// Width of the monospaced id column in a matrix row. Fixed on both platforms so the two
    /// screenshots line up.
    static let matrixIDWidth: CGFloat = 132
    /// The one card face. `secondarySystemGroupedBackground` is the platform's own "card on a
    /// grouped page" colour — `AppTheme.surface` is the *grouped* background itself, so using it
    /// here would make every card invisible against the page.
    static let cardSurface = Color(.secondarySystemGroupedBackground)
    /// Room for the floating tab bar, which otherwise covers the last card on every screen.
    static let tabBarClearance: CGFloat = AppSpacing.xxl.value
}

extension View {
    /// The single card style: surface background, `l` inset, one radius.
    func demoCard() -> some View {
        self
            .padding(AppSpacing.l.value)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DemoChrome.cardSurface, in: RoundedRectangle(cornerRadius: DemoChrome.cardRadius))
    }

    /// A tighter card used for rows inside the matrix (the matrix itself is one big card).
    func demoRowCard() -> some View {
        self
            .padding(AppSpacing.m.value)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DemoChrome.cardSurface, in: RoundedRectangle(cornerRadius: DemoChrome.cardRadius))
    }
}

/// `PASS` / `FAIL` / `SKIPPED` — the only three words, in the severity order the contract fixes.
struct StatusBadge: View {
    let status: CapabilityStatus

    private var color: Color {
        switch status {
        case .pass: return .green
        case .fail: return .red
        case .skipped: return .secondary
        }
    }

    var body: some View {
        Text(status.rawValue)
            .font(.caption2.weight(.bold).monospaced())
            .foregroundStyle(color)
            .padding(.horizontal, AppSpacing.s.value)
            .padding(.vertical, AppSpacing.xxs.value)
            .overlay(
                RoundedRectangle(cornerRadius: DemoChrome.cardRadius / 2)
                    .stroke(color, lineWidth: 1)
            )
            .accessibilityIdentifier("status-\(status.rawValue)")
    }
}

/// Section header used by every tab: a small caps label plus an optional trailing count.
struct DemoSectionHeader: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A labelled key/value line — the demo's only way of showing "an actual value came back".
struct DemoFactRow: View {
    let key: String
    let value: String

    var body: some View {
        HStack(alignment: .top, spacing: AppSpacing.s.value) {
            Text(key)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .frame(width: 108, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Output box for the Diagnostics tab: monospaced, scrollable, capped height.
struct DemoOutput: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xxs.value) {
            if lines.isEmpty {
                Text("no output yet").font(.caption.monospaced()).foregroundStyle(.secondary)
            } else {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(AppSpacing.s.value)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: DemoChrome.cardRadius / 2))
    }
}
