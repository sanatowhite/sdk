import AppKitCommon
import Foundation

/// One file attached to a feedback mail.
///
/// `contents` is `Data`, not a URL: iOS hands attachments to `MFMailComposeViewController` as bytes, and a
/// `mailto:` fallback cannot carry files at all. Keeping the value in memory means the composer never
/// gets a path it could leak or that could disappear between "attach" and "send".
public struct FeedbackAttachment: Equatable, Sendable {
    public let filename: String
    public let mimeType: String
    public let contents: Data

    public init(filename: String, mimeType: String, contents: Data) {
        self.filename = filename
        self.mimeType = mimeType
        self.contents = contents
    }
}

/// A ready-to-send feedback mail.
public struct FeedbackMail: Equatable, Sendable {
    public let recipient: String
    public let subject: String
    public let body: String
    public let attachments: [FeedbackAttachment]

    public init(recipient: String, subject: String, body: String, attachments: [FeedbackAttachment] = []) {
        self.recipient = recipient
        self.subject = subject
        self.body = body
        self.attachments = attachments
    }
}

/// How the hand-off ended. The host needs this to decide whether to say anything: `presented` and
/// `openedExternally` are successes, `unavailable` needs a message (no mail account, no `mailto:`
/// handler), and silently doing nothing is the one outcome a feedback button must never have.
public enum FeedbackComposeOutcome: Equatable, Sendable {
    case presented
    /// Handed to the system's mail client through a `mailto:` URL. **Attachments are lost on this
    /// path** — `mailto:` has no way to carry files.
    case openedExternally
    case unavailable(String)

    public var isSuccess: Bool {
        switch self {
        case .presented, .openedExternally: return true
        case .unavailable: return false
        }
    }

    /// What to show the user afterwards. `nil` for the two success paths — the mail client is now on
    /// screen, so a second banner is noise — and the reason for `.unavailable`, which is the only
    /// outcome where the user has to do something else.
    public var userMessage: String? {
        switch self {
        case .presented, .openedExternally: return nil
        case let .unavailable(reason): return reason
        }
    }
}

/// The compose seam.
///
/// Android's equivalent is an `ACTION_SEND_MULTIPLE` intent handed to whatever mail client is installed;
/// iOS has two very different mechanisms (`MFMailComposeViewController`, which can attach files but is
/// unavailable when no mail account exists, and `mailto:`, which always has a chance of working but
/// cannot attach anything). Both live behind this one protocol so `FeatureFeedback` never has to pick,
/// and so a host can plug in its own backend (a form POST, an Intercom-style SDK) without touching the
/// screen.
public protocol FeedbackMailComposer: AnyObject, Sendable {
    /// Cheap, synchronous feasibility check (`MFMailComposeViewController.canSendMail()`, or "can this
    /// host open a `mailto:` URL"). The screen uses it to explain itself *before* the user types.
    var canCompose: Bool { get }

    func compose(_ mail: FeedbackMail) async -> FeedbackComposeOutcome
}

/// Where log attachments come from.
///
/// ⚠️ **Deliberately not `AppKitLogKit`.** `FeatureFeedback`'s edges are `AppKitCommon`,
/// `AppKitTelemetry`, `AppKitUI` (see `Package.swift`), and the module graph forbids a `Feature*` from
/// reaching a Tier-0 kit it was not given. The host bridges it, and the bridge is small enough to paste:
///
/// ```swift
/// final class LogArchives: FeedbackLogAttachmentProvider {
///     let logKit: LogKit                       // AppKitLogKit
///     func logAttachments() async -> [FeedbackAttachment] {
///         logKit.archiveURLs().compactMap { url in
///             try? FeedbackAttachment(filename: url.lastPathComponent,
///                                     mimeType: "application/octet-stream",
///                                     contents: Data(contentsOf: url))
///         }
///     }
/// }
/// ```
///
/// Two things that bridge has to decide for itself, which is the other reason it is not in here: the
/// archives are **encrypted** (`LogKit.export(to:)` can bundle them, but the recipient still needs the
/// private key), and reading them off disk is work a user did not ask for unless they ticked
/// "attach diagnostics" — `FeedbackMailSender` already gates on exactly that.
///
/// Android reads a `RingLogBuffer` from `:core-telemetry` instead; a Swift package has no equivalent
/// in-memory ring buffer, so the seam is a protocol rather than a concrete type. Nothing here blocks on
/// the file system: an implementation that returns `[]` is a valid "logs unavailable right now".
public protocol FeedbackLogAttachmentProvider: AnyObject, Sendable {
    func logAttachments() async -> [FeedbackAttachment]
}

/// The default: no attachments. A host without logging configured still gets a working feedback button.
public final class NoLogAttachmentProvider: FeedbackLogAttachmentProvider, Sendable {
    public static let shared = NoLogAttachmentProvider()

    public init() {}

    public func logAttachments() async -> [FeedbackAttachment] { [] }
}
