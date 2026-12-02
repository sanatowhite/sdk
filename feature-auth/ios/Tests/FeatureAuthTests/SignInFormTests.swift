import XCTest
@testable import FeatureAuth
import AppKitAuth

final class SignInFormTests: XCTestCase {
    func testEmptyEmailIsRejected() {
        XCTAssertEqual(SignInForm(email: "", password: "x").validationMessage, "Enter your email address.")
    }

    func testMalformedEmailIsRejected() {
        XCTAssertNotNil(SignInForm(email: "not-an-email", password: "password1").validationMessage)
        XCTAssertNotNil(SignInForm(email: "a@b", password: "password1").validationMessage)
        XCTAssertNotNil(SignInForm(email: "@b.com", password: "password1").validationMessage)
    }

    func testPlusAddressingIsAccepted() {
        // A strict regex would reject this; the only authority on validity is the backend.
        XCTAssertTrue(SignInForm(email: "a+b@example.com", password: "password1").canSubmit)
    }

    func testMissingPasswordIsRejected() {
        XCTAssertEqual(SignInForm(email: "a@b.com", password: "").validationMessage, "Enter your password.")
    }

    func testSignUpRequiresEightCharactersButSignInDoesNot() {
        let short = SignInForm(mode: .signUp, email: "a@b.com", password: "short")
        XCTAssertEqual(short.validationMessage, "Use at least 8 characters.")

        let existingAccount = SignInForm(mode: .signIn, email: "a@b.com", password: "short")
        XCTAssertNil(
            existingAccount.validationMessage,
            "an existing password may predate a newer minimum-length rule; never lock the user out client-side"
        )
    }

    func testValidFormHasNoMessage() {
        XCTAssertNil(SignInForm(email: "a@b.com", password: "password1").validationMessage)
        XCTAssertTrue(SignInForm(mode: .signUp, email: "a@b.com", password: "password1").canSubmit)
    }

    func testEmailIsValidatedAfterTrimingSurroundingWhitespace() {
        XCTAssertTrue(SignInForm(email: "  a@b.com  ", password: "password1").canSubmit)
    }
}
