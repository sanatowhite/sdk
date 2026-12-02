import Foundation

/// `AppKitAuth`'s equivalent of `AppError` — a domain error belongs to its owning capability
/// module and is never promoted to `AppKitCommon`. Modelled as struct + `Kind` for the same
/// reason as `AppError`: tests assert on `.kind` without pattern-matching an associated value.
public struct AuthError: Error {
    public enum Kind: String, Sendable, Equatable {
        case invalidEmail
        /// Wrong password **or** unknown account — see the note below.
        ///
        /// ⚠️ With email-enumeration protection on (the default on newer backends), "wrong
        /// password" and "no such account" collapse into this one error. UI copy must stay
        /// neutral ("email or password is incorrect"); saying "no account with that email" is
        /// both wrong and a privacy leak.
        case invalidCredentials
        /// Only surfaces on backends without enumeration protection.
        case userNotFound
        case userDisabled
        /// The password was **right**, but the account has not confirmed its email address yet.
        ///
        /// Deliberately distinct from `.invalidCredentials`: reporting a pending confirmation as a
        /// credential failure sends the user off to retype a password that works, when the only
        /// recovery path is "resend the verification email and click the link". Backends answer this
        /// only for a caller who already proved the password (or just signed up), so it does not
        /// widen the enumeration surface that `.invalidCredentials` deliberately narrows.
        case emailNotVerified
        case emailAlreadyInUse
        case weakPassword
        /// The email is already claimed by a **different** sign-in method (signed up with
        /// Apple, now tries email + password). `conflictID` lets a UI drive account linking.
        case accountExistsWithDifferentCredential
        case providerNotEnabled
        case invalidPhoneNumber
        case invalidVerificationCode
        case verificationCodeExpired
        /// User dismissed the sign-in sheet. Never surface as an error banner.
        case cancelled
        case noCredentialAvailable
        case requiresRecentLogin
        case notSignedIn
        case tooManyRequests
        case network
        case unknown
    }

    public let kind: Kind
    public let email: String?
    /// Opaque handle for the account-linking flow (see `.accountExistsWithDifferentCredential`).
    public let conflictID: String?
    public let provider: AuthProvider?
    /// Raw provider error code, preserved purely for diagnosability.
    public let code: String?
    public let underlying: (any Error)?

    public init(
        kind: Kind,
        email: String? = nil,
        conflictID: String? = nil,
        provider: AuthProvider? = nil,
        code: String? = nil,
        underlying: (any Error)? = nil
    ) {
        self.kind = kind
        self.email = email
        self.conflictID = conflictID
        self.provider = provider
        self.code = code
        self.underlying = underlying
    }
}

extension AuthError: LocalizedError {
    public var errorDescription: String? {
        switch kind {
        case .invalidEmail: return "Malformed email address."
        case .invalidCredentials: return "Email or password is incorrect."
        case .userNotFound: return "No account with that email."
        case .userDisabled: return "This account is disabled."
        case .emailNotVerified: return "Please confirm your email address first."
        case .emailAlreadyInUse: return "That email is already in use."
        case .weakPassword: return "Please choose a stronger password."
        case .accountExistsWithDifferentCredential:
            return "This account was created with a different sign-in method."
        case .providerNotEnabled: return "This sign-in method is not enabled."
        case .invalidPhoneNumber: return "Malformed phone number."
        case .invalidVerificationCode: return "Wrong verification code."
        case .verificationCodeExpired: return "The verification code expired."
        case .cancelled: return "Cancelled."
        case .noCredentialAvailable: return "No credential available."
        case .requiresRecentLogin: return "Please sign in again to continue."
        case .notSignedIn: return "You are not signed in."
        case .tooManyRequests: return "Too many attempts. Try again later."
        case .network: return "Network unavailable."
        case .unknown: return code.map { "Unhandled auth error: \($0)" } ?? "Unhandled auth error."
        }
    }
}
