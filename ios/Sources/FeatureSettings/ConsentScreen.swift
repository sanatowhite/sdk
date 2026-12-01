import AppKitUI
import SwiftUI

/// Whether the user has to see the consent page before the app may collect anything.
///
/// Mirrors Android's `CURRENT_CONSENT_VERSION` + `AppEntryViewModel.consentRequired`: the stored
/// version is compared against a **content revision counter**, not against the app version — bump
/// `currentVersion` only when the documents changed materially, and every existing user sees the page
/// once more.
public enum ConsentPolicy {
    /// Bump when the privacy policy or terms change materially. Never tie this to the app version.
    public static let currentVersion = 1

    /// `nil` means "the stored value has not been read yet" — and `nil` must **not** be treated as
    /// "consent given" (that would let an unread store silently skip a legal gate) nor as a decision
    /// the caller can act on. The consent page is the conservative answer, exactly like Android's
    /// `AppEntryViewModel` resolving `nil`/timeout to "required".
    public static func isRequired(storedVersion: Int?) -> Bool {
        guard let storedVersion else { return true }
        return storedVersion < currentVersion
    }

    public static func isSatisfied(storedVersion: Int?) -> Bool {
        !isRequired(storedVersion: storedVersion)
    }
}

/// The consent gate. Stateless — the host persists `ConsentPolicy.currentVersion` in
/// `UserSettingsRepository.setConsentVersion` and decides when to show this.
///
/// Deferred work (telemetry collectors, background sync) must not run before this page is accepted:
/// accepting only writes the version, and whether anything is actually reported is then governed by
/// the user's own telemetry toggle. The two gates stack, which is why an un-accepted user cannot be
/// collected from.
public struct ConsentScreen: View {
    @Environment(\.appTheme) private var theme

    private let texts: SettingsTexts
    private let onAccept: () -> Void
    private let onViewPrivacyPolicy: (() -> Void)?
    private let onViewTermsOfService: (() -> Void)?

    public init(
        texts: SettingsTexts = .default,
        onAccept: @escaping () -> Void,
        onViewPrivacyPolicy: (() -> Void)? = nil,
        onViewTermsOfService: (() -> Void)? = nil
    ) {
        self.texts = texts
        self.onAccept = onAccept
        self.onViewPrivacyPolicy = onViewPrivacyPolicy
        self.onViewTermsOfService = onViewTermsOfService
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Text(texts.consentTitle)
                .font(.title3.weight(.semibold))
            Text(texts.consentBody)
                .font(.subheadline)
                .foregroundStyle(theme.onSurfaceMuted)
                .fixedSize(horizontal: false, vertical: true)

            // Only offer a document the host actually supplied — a link to an empty page is a
            // compliance problem dressed up as a feature.
            if texts.hasDocument(for: .privacyPolicy), let onViewPrivacyPolicy {
                Button(texts.privacyPolicyTitle, action: onViewPrivacyPolicy)
                    .font(.footnote)
            }
            if texts.hasDocument(for: .termsOfService), let onViewTermsOfService {
                Button(texts.termsOfServiceTitle, action: onViewTermsOfService)
                    .font(.footnote)
            }

            Button(action: onAccept) {
                Text(texts.consentAcceptTitle)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle(texts.consentTitle)
    }
}
