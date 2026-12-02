import AppKitUI
import AppKitUpdateChecker
import SwiftUI

/// The copy an update prompt shows.
///
/// Split out from the view so the wording rules — which are the part that actually matters
/// (a forced update must not render a "later" button; release notes must not push the primary
/// action off-screen) — are assertable without a snapshot test.
public struct UpdatePromptText: Equatable {
    public let title: String
    public let body: String
    public let primaryAction: String
    /// `nil` for a forced update — there is no way out.
    public let secondaryAction: String?

    public init(title: String, body: String, primaryAction: String, secondaryAction: String?) {
        self.title = title
        self.body = body
        self.primaryAction = primaryAction
        self.secondaryAction = secondaryAction
    }

    public static func make(for info: UpdateInfo, isForced: Bool? = nil) -> UpdatePromptText {
        let forced = isForced ?? info.force
        let notes = info.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = notes.isEmpty
            ? "Version \(info.versionName) is available."
            : "Version \(info.versionName) is available.\n\n\(notes)"
        return UpdatePromptText(
            title: forced ? "Update required" : "Update available",
            body: body,
            primaryAction: "Update",
            secondaryAction: forced ? nil : "Later"
        )
    }
}

/// The update dialog. Stateless: the host owns the `UpdateChecker` and decides when to show it.
public struct UpdateDialog: View {
    @Environment(\.appTheme) private var theme

    private let text: UpdatePromptText
    private let onUpdate: () -> Void
    private let onDismiss: (() -> Void)?

    public init(
        info: UpdateInfo,
        onUpdate: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.init(
            text: UpdatePromptText.make(for: info),
            onUpdate: onUpdate,
            onDismiss: onDismiss
        )
    }

    public init(
        text: UpdatePromptText,
        onUpdate: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.text = text
        self.onUpdate = onUpdate
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Text(text.title)
                .font(.title3.weight(.semibold))
            Text(text.body)
                .font(.subheadline)
                .foregroundStyle(theme.onSurfaceMuted)
            HStack(spacing: AppSpacing.s.value) {
                if let secondary = text.secondaryAction, let onDismiss {
                    Button(secondary, action: onDismiss)
                        .buttonStyle(.bordered)
                }
                Button(text.primaryAction, action: onUpdate)
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(AppSpacing.l.value)
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
        .padding(AppSpacing.m.value)
    }
}

/// Opens the App Store page for an update.
///
/// The iOS "install" step. Android's `:updatechecker` downloads and verifies an APK; here the OS
/// owns that entirely, so all a caller can do is hand the user to the Store — and that URL
/// building is worth a shared function so no call site hand-writes it.
public enum UpdateLauncher {
    public static func storeURL(for info: UpdateInfo) -> URL? {
        info.storeURL
    }
}
