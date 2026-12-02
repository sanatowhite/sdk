import AppKitAuth

/// "Which methods does this host *want* to offer" — an intent, not a result.
///
/// What the sign-in screen finally renders is the intersection of this config and
/// `AuthRepository.availableProviders()` (a host without Google configured, or with Apple sign-in
/// switched off in its entitlement, must not show a button that cannot work). Android's
/// `AuthPageConfig` has the same shape and the same "intersect at the entry point" rule.
public struct AuthPageConfig: Equatable, Sendable {
    public var emailPasswordEnabled: Bool
    public var googleEnabled: Bool
    public var appleEnabled: Bool
    public var phoneEnabled: Bool

    public init(
        emailPasswordEnabled: Bool = true,
        googleEnabled: Bool = true,
        appleEnabled: Bool = true,
        phoneEnabled: Bool = true
    ) {
        self.emailPasswordEnabled = emailPasswordEnabled
        self.googleEnabled = googleEnabled
        self.appleEnabled = appleEnabled
        self.phoneEnabled = phoneEnabled
    }

    /// Render order, most-used first. `password` therefore leads the contacts/social section, which
    /// is what every sign-in screen in the wild does; `anonymous`/`unknown` never get a button.
    public static let canonicalOrder: [AuthProvider] = [.password, .google, .apple, .phone]

    /// The buttons to show, in `canonicalOrder`.
    ///
    /// Pure and order-stable so the row set is assertable in a unit test — a sign-in screen that
    /// silently reorders its providers between launches is the kind of bug nobody files.
    public func enabledProviders(from available: Set<AuthProvider>) -> [AuthProvider] {
        Self.canonicalOrder.filter { provider in
            guard available.contains(provider) else { return false }
            switch provider {
            case .password: return emailPasswordEnabled
            case .google: return googleEnabled
            case .apple: return appleEnabled
            case .phone: return phoneEnabled
            case .anonymous, .unknown: return false
            }
        }
    }

    /// Google/Apple only — the two providers that get an "or continue with" button. Kept next to
    /// `enabledProviders` so a screen never re-derives the set by hand.
    public func federatedProviders(from available: Set<AuthProvider>) -> [AuthProvider] {
        enabledProviders(from: available).filter { $0 == .google || $0 == .apple }
    }

    public func showsEmailPassword(from available: Set<AuthProvider>) -> Bool {
        enabledProviders(from: available).contains(.password)
    }

    public func showsPhone(from available: Set<AuthProvider>) -> Bool {
        enabledProviders(from: available).contains(.phone)
    }
}
