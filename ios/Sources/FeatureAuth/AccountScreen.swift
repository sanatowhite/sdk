import AppKitAuth
import AppKitUI
import SwiftUI

/// What the account page shows about the signed-in identity.
///
/// A value instead of the view reading `AuthUser` directly, so the "which field wins" rule
/// (`displayName` → `email` → `phoneNumber`) is assertable and the fallback order is one place.
public struct AccountSummary: Equatable, Sendable {
    public let displayName: String?
    public let email: String?
    public let phoneNumber: String?
    public let isEmailVerified: Bool
    /// `[.password, .apple]`-style list, already sorted for display (`provider` order is the
    /// `AuthProvider` declaration order, which is stable enough to show).
    public let providers: [AuthProvider]

    public init(user: AuthUser) {
        self.displayName = user.displayName
        self.email = user.email
        self.phoneNumber = user.phoneNumber
        self.isEmailVerified = user.isEmailVerified
        self.providers = AuthProvider.allCases.filter { user.providers.contains($0) }
    }

    /// The one line to show at the top. Empty strings count as absent — a backend that returns
    /// `""` for an unused display name must not produce a blank header.
    public var identity: String? {
        for candidate in [displayName, email, phoneNumber] {
            if let candidate, !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return candidate
            }
        }
        return nil
    }

    /// Shown as a hint next to the address when the backend knows it is unverified, and never when
    /// the email itself is absent.
    public var verificationNote: String? {
        guard email != nil, !isEmailVerified else { return nil }
        return "Your email address isn't verified yet."
    }
}

/// The signed-in account page: who you are, how you signed in, and the way out.
///
/// ⚠️ `onSignOut` only **requests** a sign-out; it does not navigate. On Android the equivalent
/// screen deliberately does not navigate either (`AccountViewModel.signOut()` just flips
/// `AuthState`, and `AuthSessionHost` is the single place that reacts to `signedIn → signedOut` and
/// clears the stack). Replicating that here keeps "user tapped sign out" and "the server revoked the
/// session" on the exact same code path — and keeps this screen free of routing knowledge.
public struct AccountScreen: View {
    @Environment(\.appTheme) private var theme

    private let summary: AccountSummary?
    private let signingOut: Bool
    private let onSignOut: () -> Void
    private let onNavigateBack: () -> Void

    /// Convenience for the common case: the host already has the `AuthUser`.
    public init(
        user: AuthUser?,
        signingOut: Bool = false,
        onSignOut: @escaping () -> Void,
        onNavigateBack: @escaping () -> Void = {}
    ) {
        self.init(
            summary: user.map(AccountSummary.init(user:)),
            signingOut: signingOut,
            onSignOut: onSignOut,
            onNavigateBack: onNavigateBack
        )
    }

    public init(
        summary: AccountSummary?,
        signingOut: Bool = false,
        onSignOut: @escaping () -> Void,
        onNavigateBack: @escaping () -> Void = {}
    ) {
        self.summary = summary
        self.signingOut = signingOut
        self.onSignOut = onSignOut
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            if let summary {
                if let identity = summary.identity {
                    Text("Signed in as \(identity)")
                        .font(.body)
                }
                if let note = summary.verificationNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(theme.onSurfaceMuted)
                }
                if !summary.providers.isEmpty {
                    Text("Sign-in methods: \(providerList(summary.providers))")
                        .font(.footnote)
                        .foregroundStyle(theme.onSurfaceMuted)
                }
            } else {
                Text("You're not signed in.")
                    .font(.subheadline)
                    .foregroundStyle(theme.onSurfaceMuted)
            }

            AuthSecondaryButton(
                title: signingOut ? "Signing out…" : "Sign out",
                isBusy: signingOut,
                isEnabled: summary != nil,
                action: onSignOut
            )

            // The account page sits *outside* the auth graph, so leaving it is `AuthAction.dismissAccount`
            // rather than a pop. A host that presents it in its own `NavigationStack` gets the system back
            // button too; this keeps a host that drives `AuthFlow` directly equally able to leave.
            Button("Back", action: onNavigateBack)
                .font(.footnote)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Account")
    }

    private func providerList(_ providers: [AuthProvider]) -> String {
        providers.map(\.rawValue).joined(separator: ", ")
    }
}
