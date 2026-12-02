import AppKitAuth
import AppKitCommon
import Foundation

/// `AuthError` → user-facing copy. **The** single mapping point.
///
/// Screens take an already-resolved `String?` (`errorMessage`), never an `AuthError`: that keeps a
/// screenshot-testable view free of the domain module, and it makes "which words does the user see
/// for this failure" one table instead of six inline `switch`es.
///
/// `.cancelled` deliberately maps to `nil` — the user dismissed the provider's sheet, so there is
/// nothing to report. Callers that reach this function with `.cancelled` get no banner; anything
/// else keeps the error surface visible.
///
/// Android's equivalent is `authErrorMessage(error)` in `AuthErrorMessages.kt`. The copy is not
/// translated 1:1 (that side resolves strings through `stringResource`); what must stay identical
/// is the **grouping**: `.invalidCredentials` and `.userNotFound` render the *same* neutral sentence.
public enum AuthErrorMessages {
    /// `nil` means "show nothing".
    public static func text(for error: AuthError) -> String? {
        text(for: error.kind)
    }

    /// `nil` means "show nothing" (only `.cancelled`).
    public static func text(for kind: AuthError.Kind) -> String? {
        switch kind {
        case .invalidEmail:
            return "That email address doesn't look right."
        case .invalidCredentials:
            // ⚠️ Neutral on purpose. With email-enumeration protection on (the default on newer
            // backends) "wrong password" and "no such account" are the same error; telling the user
            // which one it was would be both wrong and a privacy leak. `.userNotFound` only exists
            // on backends *without* that protection, and must not become a more specific message.
            return "Email or password is incorrect."
        case .userNotFound:
            return text(for: .invalidCredentials)
        case .userDisabled:
            return "This account has been disabled."
        case .emailNotVerified:
            // The password was right; the account just hasn't clicked the verification link. Never
            // fold this into `.invalidCredentials` — that sends the user off to retype a working one.
            return "Please confirm your email address before signing in."
        case .emailAlreadyInUse:
            return "That email is already in use. Try signing in instead."
        case .weakPassword:
            return "Choose a stronger password."
        case .accountExistsWithDifferentCredential:
            // v1 ships no account-linking flow (see AppKitAuth's README): the instruction to reuse
            // the original provider *is* the resolution UI.
            return "This account was created with a different sign-in method. Use the one you signed up with."
        case .providerNotEnabled:
            return "This sign-in method isn't available right now."
        case .invalidPhoneNumber:
            return "That phone number doesn't look right."
        case .invalidVerificationCode:
            return "That code is incorrect."
        case .verificationCodeExpired:
            return "That code has expired. Request a new one."
        case .cancelled:
            return nil
        case .noCredentialAvailable:
            return "No saved sign-in was found."
        case .requiresRecentLogin:
            return "Please sign in again to continue."
        case .notSignedIn:
            return "You're not signed in."
        case .tooManyRequests:
            return "Too many attempts. Try again in a moment."
        case .network:
            return "Check your connection and try again."
        case .unknown:
            // Never surface `error.code` here: it is a raw backend/provider string meant for logs.
            return "Something went wrong. Please try again."
        }
    }
}

/// Applies a repository result to a screen's `errorMessage` parameter.
///
/// Kept as a separate name from `AuthErrorMessages` because it also swallows "no message needed"
/// results, which include non-`AuthError` failures (a host's own repository, a stub in a test) —
/// those still deserve a message, unlike a cancelled sheet.
public enum SignInResultMapper {
    public static func message(for result: AppResult<AuthUser>) -> String? {
        switch result {
        case .success:
            return nil
        case let .failure(error):
            return message(for: error)
        }
    }

    /// For the results whose success carries no user — password reset, sign-out, verification.
    public static func message(for result: AppResult<Void>) -> String? {
        switch result {
        case .success:
            return nil
        case let .failure(error):
            return message(for: error)
        }
    }

    public static func message(for error: any Error) -> String? {
        guard let authError = error as? AuthError else {
            // Not ours: a host's repository failure or a transport error. Its own
            // `localizedDescription` is the best available truth.
            return error.localizedDescription
        }
        return AuthErrorMessages.text(for: authError)
    }
}
