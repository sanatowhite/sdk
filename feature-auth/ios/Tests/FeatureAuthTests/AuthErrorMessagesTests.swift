import AppKitAuth
import AppKitCommon
import XCTest
@testable import FeatureAuth

/// The error table is the one place user-facing copy is decided, and two of its rules are security
/// requirements rather than wording preferences — that is what these tests pin.
final class AuthErrorMessagesTests: XCTestCase {
    func testInvalidCredentialsAndUserNotFoundRenderTheSameNeutralCopy() {
        // With email-enumeration protection on, these are the *same* backend error. If the copy ever
        // diverges, the UI tells an attacker which addresses have accounts.
        let invalid = AuthErrorMessages.text(for: .invalidCredentials)
        let notFound = AuthErrorMessages.text(for: .userNotFound)
        XCTAssertNotNil(invalid)
        XCTAssertEqual(invalid, notFound)
        XCTAssertEqual(invalid, "Email or password is incorrect.")
    }

    func testInvalidCredentialsCopyNeverSaysWhichPartWasWrong() {
        let copy = try! XCTUnwrap(AuthErrorMessages.text(for: .invalidCredentials)).lowercased()
        XCTAssertFalse(copy.contains("no account"), "an unknown account must not be distinguishable")
        XCTAssertFalse(copy.contains("unknown email"))
        XCTAssertFalse(copy.contains("not found"))
    }

    func testCancelledProducesNoMessage() {
        // A dismissed provider sheet is not an error; showing a banner for it would be a lie.
        XCTAssertNil(AuthErrorMessages.text(for: .cancelled))
        XCTAssertNil(AuthErrorMessages.text(for: AuthError(kind: .cancelled)))
    }

    func testEveryOtherKindHasNonEmptyCopy() {
        for kind in allKinds where kind != .cancelled {
            let copy = AuthErrorMessages.text(for: kind)
            XCTAssertNotNil(copy, "\(kind) must have copy")
            XCTAssertFalse(copy?.isEmpty ?? true, "\(kind) must not render an empty banner")
        }
    }

    func testUnknownNeverLeaksTheRawProviderCode() {
        let error = AuthError(kind: .unknown, code: "ERROR_INTERNAL_42")
        let copy = try! XCTUnwrap(AuthErrorMessages.text(for: error))
        XCTAssertFalse(copy.contains("ERROR_INTERNAL_42"), "raw codes belong in logs, not in the UI")
    }

    func testSignInResultMapperSwallowsOnlyCancellation() {
        XCTAssertNil(SignInResultMapper.message(for: AppResult<AuthUser>.success(Self.user)))
        XCTAssertNil(SignInResultMapper.message(for: AppResult<AuthUser>.failure(AuthError(kind: .cancelled))))
        XCTAssertEqual(
            SignInResultMapper.message(for: AppResult<AuthUser>.failure(AuthError(kind: .network))),
            "Check your connection and try again."
        )
    }

    func testSignInResultMapperForwardsForeignErrorsVerbatim() {
        struct BackendError: LocalizedError {
            var errorDescription: String? { "The server said no." }
        }
        XCTAssertEqual(SignInResultMapper.message(for: AppResult<Void>.failure(BackendError())), "The server said no.")
    }

    // MARK: - Helpers

    private static let user = AuthUser(uid: "u1", email: "a@b.com")

    private var allKinds: [AuthError.Kind] {
        [
            .invalidEmail, .invalidCredentials, .userNotFound, .userDisabled, .emailAlreadyInUse,
            .weakPassword, .accountExistsWithDifferentCredential, .providerNotEnabled,
            .invalidPhoneNumber, .invalidVerificationCode, .verificationCodeExpired, .cancelled,
            .noCredentialAvailable, .requiresRecentLogin, .notSignedIn, .tooManyRequests, .network,
            .unknown,
        ]
    }
}
