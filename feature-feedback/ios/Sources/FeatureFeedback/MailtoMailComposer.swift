import AppKitCommon
import Foundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The default composer: hand the mail to the system's default client through a `mailto:` URL.
///
/// Why this is the default rather than `MFMailComposeViewController`: `canSendMail()` returns `false`
/// when no mail account is configured, so a MessageUI-only implementation means a user with Gmail as a
/// browser tab sees a feedback button that does nothing. `mailto:` is the only mechanism that always has
/// a chance of working — at the cost of dropping attachments, which `FeedbackComposeOutcome` reports
/// honestly (`openedExternally`) instead of pretending they were included.
///
/// The URL construction is deliberately explicit (`URLComponents` with a query item per field) rather
/// than string concatenation: a subject containing `&` or a newline is exactly the input a bug report
/// contains.
public final class MailtoMailComposer: FeedbackMailComposer, Sendable {
    /// `@Sendable` because the composer itself is `Sendable` (see `FeedbackMailComposer`) and this is
    /// its one stored property. The production value is `systemOpen`, whose whole body is a
    /// `withCheckedContinuation` around a main-actor hop and therefore captures nothing; a test
    /// double that records calls owns its own lock, which is the same contract `@Sendable` states.
    private let open: @Sendable (URL) async -> Bool

    public init(open: @escaping @Sendable (URL) async -> Bool = MailtoMailComposer.systemOpen) {
        self.open = open
    }

    public var canCompose: Bool { true }

    /// `mailto:` can carry a recipient, subject and body — nothing else. Attachments are intentionally
    /// not an error: the caller already knows it chose this composer.
    public func compose(_ mail: FeedbackMail) async -> FeedbackComposeOutcome {
        guard let url = Self.url(for: mail) else {
            return .unavailable("The message could not be encoded.")
        }
        let opened = await open(url)
        return opened ? .openedExternally : .unavailable("No mail app is available to send this.")
    }

    /// `nil` only when the recipient/subject/body cannot be percent-encoded, which in practice means the
    /// caller passed something nonsensical.
    public static func url(for mail: FeedbackMail) -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        // `mailto:` puts the recipient in the path, which is why a comma-separated list is valid there but
        // an address here must not be pre-joined with `&`.
        components.path = mail.recipient
        components.queryItems = [
            URLQueryItem(name: "subject", value: mail.subject),
            URLQueryItem(name: "body", value: mail.body),
        ]
        return components.url
    }

    /// Opens through the platform's own launcher. `UIApplication.open` cannot tell us "no handler"
    /// synchronously, so its completion flag is the answer; on macOS `NSWorkspace.open` returns it.
    public static func systemOpen(_ url: URL) async -> Bool {
        #if canImport(UIKit)
        // Hop to the main actor explicitly instead of touching `UIApplication.shared` from an arbitrary
        // task: the launch call is main-actor bound, and the continuation is resumed exactly once by the
        // completion handler inside it.
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task { @MainActor in
                UIApplication.shared.open(url, options: [:]) { success in
                    continuation.resume(returning: success)
                }
            }
        }
        #elseif canImport(AppKit)
        return NSWorkspace.shared.open(url)
        #else
        return false
        #endif
    }
}

/// Wires a draft + attachments + composer into "the user sent something".
///
/// This is the one line a host needs:
///
/// ```swift
/// let sender = FeedbackMailSender(
///     composer: SystemMailComposer(recipient: "support@example.com", presenter: { rootViewController }),
///     attachmentProvider: LogArchiveAttachments(reader: logArchiveReader),
///     recipient: "support@example.com"
/// )
/// let outcome = await sender.send(draft: draft, buildInfo: AppBuildInfo.current())
/// ```
///
/// The whole decision chain is testable without a mail client because both collaborators are protocols.
public final class FeedbackMailSender {
    private let composer: any FeedbackMailComposer
    private let attachmentProvider: any FeedbackLogAttachmentProvider
    private let recipient: String

    public init(
        composer: any FeedbackMailComposer,
        attachmentProvider: any FeedbackLogAttachmentProvider = NoLogAttachmentProvider.shared,
        recipient: String
    ) {
        self.composer = composer
        self.attachmentProvider = attachmentProvider
        self.recipient = recipient
    }

    public var canCompose: Bool { composer.canCompose }

    public func send(draft: FeedbackDraft, buildInfo: AppBuildInfo) async -> FeedbackComposeOutcome {
        // Only pay for log reading when the user actually asked for diagnostics; reading and compressing
        // archives for a mail that will not carry them is pure latency.
        let attachments = draft.includeDiagnostics ? await attachmentProvider.logAttachments() : []
        let mail = FeedbackMailBuilder.mail(
            draft: draft,
            buildInfo: buildInfo,
            recipient: recipient,
            attachments: attachments
        )
        return await composer.compose(mail)
    }
}
