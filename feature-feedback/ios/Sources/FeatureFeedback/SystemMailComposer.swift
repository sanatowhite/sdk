#if canImport(MessageUI) && canImport(UIKit)
import MessageUI
import UIKit

/// The in-app composer: `MFMailComposeViewController`, which is the only iOS mechanism that can actually
/// attach files (logs, a screenshot) to a feedback mail.
///
/// Everything about this type is behind `#if canImport(MessageUI) && canImport(UIKit)`, and that is not
/// cosmetic — `swift build` on a macOS host compiles this package too, and `MessageUI` does not exist
/// there. The guarded region ends at the type itself: a host writes
///
/// ```swift
/// #if canImport(MessageUI)
/// let composer = SystemMailComposer(recipient: supportAddress, presenter: { rootViewController })
/// #else
/// let composer = MailtoMailComposer()
/// #endif
/// ```
///
/// rather than this package pretending the capability is portable.
///
/// ⚠️ The host must **retain** the instance: `MFMailComposeViewController.mailComposeDelegate` is a weak
/// reference, so a composer that is only referenced by the call stack is deallocated the moment
/// `compose(_:)` returns and the sheet can never be dismissed.
/// `@unchecked Sendable`: both stored properties are `let`, and the one non-`Sendable` one
/// (`presenter`, a closure returning a `UIViewController?`) is **only ever invoked from inside
/// `compose(_:)`'s `MainActor.run` block** — that is the framework contract this relies on, since
/// escaping a UIKit pointer across actors is exactly what the main-actor hop prevents. The
/// `MFMailComposeViewControllerDelegate` callbacks arrive on the main thread (MessageUI documents
/// this), so the delegate half is main-actor-serialized too.
public final class SystemMailComposer: NSObject, FeedbackMailComposer, MFMailComposeViewControllerDelegate, @unchecked Sendable {
    private let recipient: String
    private let presenter: () -> UIViewController?

    /// - Parameters:
    ///   - recipient: the support address the mail is addressed to.
    ///   - presenter: returns the view controller to present the sheet from. Returning `nil` (nothing on
    ///     screen yet) is reported as `.unavailable` rather than dropped.
    public init(recipient: String, presenter: @escaping () -> UIViewController?) {
        self.recipient = recipient
        self.presenter = presenter
    }

    public var canCompose: Bool { MFMailComposeViewController.canSendMail() }

    public func compose(_ mail: FeedbackMail) async -> FeedbackComposeOutcome {
        // UIKit presentation is main-thread-only, and `compose` is a plain `async` function with no
        // actor isolation, so a host calling it from `Task.detached` or from its own actor would
        // construct the controller and present it off-main (layout assertions, or a sheet that
        // never appears). `MailtoMailComposer` already hops to the main actor for the same reason;
        // this one silently did not. The hop is internal so the protocol stays unchanged.
        return await MainActor.run { [self] in
            guard canCompose else {
                return .unavailable("This device has no mail account configured.")
            }
            guard let presenter = presenter() else {
                return .unavailable("Nothing is on screen to present the composer from.")
            }

            let controller = MFMailComposeViewController()
            controller.mailComposeDelegate = self
            controller.setToRecipients([mail.recipient.isEmpty ? recipient : mail.recipient])
            controller.setSubject(mail.subject)
            controller.setMessageBody(mail.body, isHTML: false)
            for attachment in mail.attachments {
                controller.addAttachmentData(
                    attachment.contents,
                    mimeType: attachment.mimeType,
                    fileName: attachment.filename
                )
            }

            // Presentation is asynchronous even though `compose` is not waiting for the user to finish:
            // the outcome of "did the sheet appear" is known once `present` returns, and waiting for the
            // user to tap Send would keep the caller's task alive for as long as they stare at the sheet.
            presenter.present(controller, animated: true)
            return .presented
        }
    }

    // MARK: - MFMailComposeViewControllerDelegate

    public func mailComposeController(
        _ controller: MFMailComposeViewController,
        didFinishWith result: MFMailComposeResult,
        error: (any Error)?
    ) {
        // The delegate is the only thing that can dismiss the sheet — `MFMailComposeViewController` never
        // dismisses itself, and forgetting this is the classic "frozen feedback screen" bug.
        controller.dismiss(animated: true)
    }
}
#endif
