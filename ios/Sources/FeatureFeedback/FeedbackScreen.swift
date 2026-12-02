import AppKitCommon
import AppKitTelemetry
import AppKitUI
import SwiftUI

/// The feedback message being composed.
///
/// A value type with an explicit `isSubmittable` rule instead of inline `.disabled(...)` logic, so
/// "can I send this" is unit-testable and cannot drift between the button and the keyboard's
/// submit action.
///
/// `includeDiagnostics` defaults to **false**: attached logs contain whatever the app has been
/// doing, including third-party content the user was looking at. Attaching them is the user's
/// choice, never our default (Android's `:feature-feedback` made the same change — both attachment
/// toggles are opt-in there).
public struct FeedbackDraft: Equatable {
    public static let maxMessageLength = 4_000

    public var message: String
    public var includeDiagnostics: Bool

    public init(message: String = "", includeDiagnostics: Bool = false) {
        self.message = message
        self.includeDiagnostics = includeDiagnostics
    }

    public var trimmedMessage: String {
        message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isSubmittable: Bool {
        trimmedMessage.count >= 4 && trimmedMessage.count <= Self.maxMessageLength
    }

    /// What gets sent. Truncation is applied here rather than at the network boundary so the
    /// character count shown to the user is truthful.
    public var payload: String {
        String(trimmedMessage.prefix(Self.maxMessageLength))
    }
}

/// Feedback page — local compose with an optional log attachment.
///
/// **Stateless**, like every other screen in this package: `@State` is not available under a
/// Command Line Tools toolchain (the SwiftUI macros ship only with full Xcode), so the host owns
/// the draft and this view renders it. That constraint happens to land on the better structure —
/// the same Screen/Route split Android's `:feature-*` modules use.
///
/// No email compose sheet (Android opens an `ACTION_SENDTO` intent): iOS has
/// `MFMailComposeViewController`, which is unavailable when no mail account is configured, so the
/// host decides. This view only produces the text; `onSubmit` is where the host posts it.
public struct FeedbackScreen: View {
    @Environment(\.appTheme) private var theme

    private let draft: FeedbackDraft
    private let isSubmitting: Bool
    private let errorMessage: String?
    private let canComposeMail: Bool
    private let attachmentCount: Int
    private let onDraftChange: (FeedbackDraft) -> Void
    private let onSubmit: (FeedbackDraft) -> Void
    private let onAttachLogs: (() -> Void)?
    private let telemetry: any Telemetry

    public init(
        draft: FeedbackDraft = FeedbackDraft(),
        isSubmitting: Bool = false,
        errorMessage: String? = nil,
        canComposeMail: Bool = true,
        attachmentCount: Int = 0,
        telemetry: any Telemetry = NoOpTelemetry.shared,
        onDraftChange: @escaping (FeedbackDraft) -> Void = { _ in },
        onAttachLogs: (() -> Void)? = nil,
        onSubmit: @escaping (FeedbackDraft) -> Void
    ) {
        self.draft = draft
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
        self.canComposeMail = canComposeMail
        self.attachmentCount = attachmentCount
        self.telemetry = telemetry
        self.onDraftChange = onDraftChange
        self.onAttachLogs = onAttachLogs
        self.onSubmit = onSubmit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Text("Tell us what happened")
                .font(.headline)

            TextEditor(
                text: Binding(
                    get: { draft.message },
                    set: { onDraftChange(FeedbackDraft(message: $0, includeDiagnostics: draft.includeDiagnostics)) }
                )
            )
            .frame(minHeight: 160)
            .padding(AppSpacing.s.value)
            .background(theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))

            Text("\(draft.trimmedMessage.count)/\(FeedbackDraft.maxMessageLength)")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(
                "Attach diagnostics",
                isOn: Binding(
                    get: { draft.includeDiagnostics },
                    set: { onDraftChange(FeedbackDraft(message: draft.message, includeDiagnostics: $0)) }
                )
            )

            if let onAttachLogs, draft.includeDiagnostics {
                Button(attachmentLabel, action: onAttachLogs)
                    .font(.footnote)
            }

            // "No mail account configured" is a dead end the user must learn about *before* typing a
            // report, not after pressing Send.
            if !canComposeMail {
                Text("No mail client is available on this device, so this can't be sent.")
                    .font(.footnote)
                    .foregroundStyle(theme.danger)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                telemetry.event(
                    "feedback_submit",
                    params: ["diagnostics": draft.includeDiagnostics ? "1" : "0"]
                )
                onSubmit(draft)
            } label: {
                Text(isSubmitting ? "Sending…" : "Send")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!draft.isSubmittable || isSubmitting || !canComposeMail)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Feedback")
    }

    /// The button says how many files are attached, because "Review attached logs" with nothing attached
    /// is the kind of detail a user reads as a lie.
    private var attachmentLabel: String {
        if attachmentCount <= 0 { return "No logs attached yet" }
        return attachmentCount == 1 ? "Review 1 attached file" : "Review \(attachmentCount) attached files"
    }
}
