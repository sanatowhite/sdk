import Foundation

/// A signed-in identity, provider-agnostic.
///
/// Mirrors Android `:core-auth`'s `AuthUser` field for field. Carries **no token**: a token's
/// lifecycle (minutes, refreshed) is nothing like this immutable snapshot's, so it lives
/// behind `AuthTokenProvider` instead.
public struct AuthUser: Equatable, Sendable {
    public let uid: String
    public let email: String?
    public let displayName: String?
    public let photoURL: String?
    public let phoneNumber: String?
    public let isEmailVerified: Bool
    /// The template has no `signInAnonymously()`, but a backend can hand back an anonymous
    /// session anyway — without this field it would be indistinguishable from a real one.
    public let isAnonymous: Bool
    /// One account can link several providers, hence a set.
    public let providers: Set<AuthProvider>
    public let createdAtMillis: Int64?
    public let lastSignInAtMillis: Int64?

    public init(
        uid: String,
        email: String? = nil,
        displayName: String? = nil,
        photoURL: String? = nil,
        phoneNumber: String? = nil,
        isEmailVerified: Bool = false,
        isAnonymous: Bool = false,
        providers: Set<AuthProvider> = [],
        createdAtMillis: Int64? = nil,
        lastSignInAtMillis: Int64? = nil
    ) {
        self.uid = uid
        self.email = email
        self.displayName = displayName
        self.photoURL = photoURL
        self.phoneNumber = phoneNumber
        self.isEmailVerified = isEmailVerified
        self.isAnonymous = isAnonymous
        self.providers = providers
        self.createdAtMillis = createdAtMillis
        self.lastSignInAtMillis = lastSignInAtMillis
    }
}

public enum AuthProvider: String, Sendable, CaseIterable {
    case password
    case google
    case apple
    case phone
    case anonymous
    /// Unrecognised provider id — never throw, stay forward-compatible.
    case unknown
}

/// `unknown` is the entire reason this type is not a `Bool`.
///
/// On cold start, "haven't read the persisted session yet" and "confirmed signed out" must be
/// distinguishable, or the start screen flashes a sign-in form for one frame while the session
/// is being restored. (`nil`/`Unknown` plays the same role Android's `:core-auth` gives it.)
public enum AuthState: Equatable, Sendable {
    case unknown
    case signedOut(reason: SignOutReason)
    case signedIn(AuthUser)

    public var user: AuthUser? {
        if case let .signedIn(user) = self { return user }
        return nil
    }

    /// `true` only when we positively know there is no user — `unknown` is *not* signed out.
    public var isSignedOut: Bool {
        if case .signedOut = self { return true }
        return false
    }
}

public enum SignOutReason: String, Sendable {
    case userInitiated
    case sessionExpired
    case accountDisabled
    case accountDeleted
    case neverSignedIn
}
