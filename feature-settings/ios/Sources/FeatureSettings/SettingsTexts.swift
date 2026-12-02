import Foundation

/// Every string the settings pages show that a host is expected to replace.
///
/// **No company copy lives in this module.** The legal documents are the clearest case: a template
/// cannot ship a privacy policy, so `privacyPolicyMarkdown`/`termsOfServiceMarkdown` default to `nil`
/// and the document screen renders an explicit "not provided" state instead of fake text. Android
/// solves the same problem with raw resources (`StandardPagesContent.privacyPolicyRawRes` → `null`
/// hides the row); the difference is only that a Swift package has no `R.raw` to point at.
///
/// The titles below *are* defaults, because they are UI labels rather than legal claims — a host that
/// ships in another language overrides them wholesale.
public struct SettingsTexts: Equatable, Sendable {
    // MARK: Row titles
    public var privacyPolicyTitle: String
    public var termsOfServiceTitle: String
    public var checkForUpdatesTitle: String
    public var whatsNewTitle: String

    // MARK: Documents (`nil` = the host hasn't provided one)
    public var privacyPolicyMarkdown: String?
    public var termsOfServiceMarkdown: String?

    // MARK: Consent
    public var consentTitle: String
    public var consentBody: String
    public var consentAcceptTitle: String

    // MARK: Update check row
    public var checkingForUpdatesText: String
    public var upToDateText: String
    /// `{version}` is substituted by `updateAvailableText(versionName:)`. A template rather than a
    /// closure so the whole value stays `Equatable`/`Sendable` and a test can assert the substitution.
    public var updateAvailableTemplate: String
    public var updateCheckFailedText: String

    public init(
        privacyPolicyTitle: String = "Privacy policy",
        termsOfServiceTitle: String = "Terms of service",
        checkForUpdatesTitle: String = "Check for updates",
        whatsNewTitle: String = "What's new",
        privacyPolicyMarkdown: String? = nil,
        termsOfServiceMarkdown: String? = nil,
        consentTitle: String = "Before you start",
        consentBody: String = "To use this app you need to agree to its privacy policy and terms of service.",
        consentAcceptTitle: String = "Agree and continue",
        checkingForUpdatesText: String = "Checking…",
        upToDateText: String = "You're up to date.",
        updateAvailableTemplate: String = "Version {version} is available.",
        updateCheckFailedText: String = "Couldn't check for updates."
    ) {
        self.privacyPolicyTitle = privacyPolicyTitle
        self.termsOfServiceTitle = termsOfServiceTitle
        self.checkForUpdatesTitle = checkForUpdatesTitle
        self.whatsNewTitle = whatsNewTitle
        self.privacyPolicyMarkdown = privacyPolicyMarkdown
        self.termsOfServiceMarkdown = termsOfServiceMarkdown
        self.consentTitle = consentTitle
        self.consentBody = consentBody
        self.consentAcceptTitle = consentAcceptTitle
        self.checkingForUpdatesText = checkingForUpdatesText
        self.upToDateText = upToDateText
        self.updateAvailableTemplate = updateAvailableTemplate
        self.updateCheckFailedText = updateCheckFailedText
    }

    /// Neutral defaults: labels only, no legal text.
    public static let `default` = SettingsTexts()

    public func updateAvailableText(versionName: String) -> String {
        updateAvailableTemplate.replacingOccurrences(of: "{version}", with: versionName)
    }

    /// Whether a legal document row has anywhere to go. Used by the settings screen to explain why a
    /// row is inert instead of letting it open an empty page.
    public func hasDocument(for kind: SettingsRow.Kind) -> Bool {
        switch kind {
        case .privacyPolicy: return Self.isProvided(privacyPolicyMarkdown)
        case .termsOfService: return Self.isProvided(termsOfServiceMarkdown)
        default: return true
        }
    }

    /// Whitespace is not a document — a `.strings` file that resolves to `"   "` must render the
    /// "not provided" state, not an empty page that looks like a policy.
    static func isProvided(_ markdown: String?) -> Bool {
        guard let markdown else { return false }
        return !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
