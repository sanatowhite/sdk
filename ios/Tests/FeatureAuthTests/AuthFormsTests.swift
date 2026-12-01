import AppKitAuth
import XCTest
@testable import FeatureAuth

/// The forms that have no Android mirror (`SignUpForm`/`ForgotPasswordForm`/`PhoneNumberForm`/
/// `PhoneCodeForm`) plus the provider-intersection rule.
final class AuthFormsTests: XCTestCase {
    func testSignUpRequiresMatchingPasswords() {
        XCTAssertEqual(
            SignUpForm(email: "a@b.com", password: "password1", confirmPassword: "password2").validationMessage,
            "Passwords don't match."
        )
        XCTAssertTrue(SignUpForm(email: "a@b.com", password: "password1", confirmPassword: "password1").canSubmit)
    }

    func testSignUpEnforcesTheMinimumLengthBeforeItComparesPasswords() {
        // Order matters for the message the user reads: "too short" is actionable, "don't match" is
        // noise when both fields were typed identically.
        let form = SignUpForm(email: "a@b.com", password: "short", confirmPassword: "short")
        XCTAssertEqual(form.validationMessage, "Use at least 8 characters.")
    }

    func testSignUpReportsAnEmptyPasswordSeparatelyFromAMismatch() {
        XCTAssertEqual(
            SignUpForm(email: "a@b.com", password: "", confirmPassword: "").validationMessage,
            "Choose a password."
        )
    }

    func testForgotPasswordOnlyValidatesTheAddress() {
        XCTAssertFalse(ForgotPasswordForm(email: "").canSubmit)
        XCTAssertFalse(ForgotPasswordForm(email: "nope").canSubmit)
        XCTAssertTrue(ForgotPasswordForm(email: " a@b.com ").canSubmit)
    }

    func testPhoneNumberMustBeE164() {
        XCTAssertEqual(PhoneNumberForm(phoneNumber: "").validationMessage, "Enter your phone number.")
        XCTAssertEqual(
            PhoneNumberForm(phoneNumber: "4155552671").validationMessage,
            "Include the country code, starting with +."
        )
        XCTAssertEqual(PhoneNumberForm(phoneNumber: "+1415").validationMessage, "That number looks too short.")
        XCTAssertEqual(
            PhoneNumberForm(phoneNumber: "+1415abc2671").validationMessage,
            "Use digits only, with a leading +."
        )
        XCTAssertTrue(PhoneNumberForm(phoneNumber: "+14155552671").canSubmit)
        XCTAssertTrue(PhoneNumberForm(phoneNumber: " +1 415 555 2671 ").canSubmit, "spaces/dashes are how people type numbers")
    }

    func testPhoneMaskingKeepsOnlyTheCountryPrefixAndLastFourDigits() {
        XCTAssertEqual(maskPhoneNumber("+14155552671"), "+•••••••2671")
        // Same threshold as Android's `maskPhoneNumber`: at 5 characters or fewer (e.g. "+1234") there is
        // nothing left to hide, so the value is returned untouched.
        XCTAssertEqual(maskPhoneNumber("+1234"), "+1234", "too short to mask meaningfully — leave it alone")
        XCTAssertEqual(maskPhoneNumber("+12345"), "+•2345", "one masked digit at the Android-identical threshold")
    }

    func testCodeFormSanitisesPastedInput() {
        XCTAssertEqual(PhoneCodeForm.sanitized(" 123-456 "), "123456")
        XCTAssertEqual(PhoneCodeForm.sanitized("1234567"), "123456", "never more than codeLength digits")
        XCTAssertEqual(PhoneCodeForm.sanitized("12a3b4"), "1234")
    }

    func testAcceptingPastedInputProducesASubmittableForm() {
        let form = PhoneCodeForm(phoneNumberMasked: "+•••2671").accepting(" 123-456 ")
        XCTAssertEqual(form.code, "123456")
        XCTAssertTrue(form.isComplete)
        XCTAssertTrue(form.canSubmit)
    }

    func testIncompleteCodeCannotBeSubmittedAndResendIsGatedByTheCountdown() {
        var form = PhoneCodeForm(phoneNumberMasked: "+•••2671", code: "123")
        XCTAssertFalse(form.canSubmit)
        XCTAssertFalse(form.canResend)

        form.resendSecondsRemaining = 0
        XCTAssertTrue(form.canResend)
        XCTAssertFalse(form.canSubmit, "resending is not submitting")
    }

    func testProviderIntersectionIsAvailabilityTimesIntent() {
        let config = AuthPageConfig(emailPasswordEnabled: true, googleEnabled: false, appleEnabled: true, phoneEnabled: false)
        let available: Set<AuthProvider> = [.password, .google, .apple, .phone]

        // Apple is wanted and available; Google is available but the host turned it off; phone is
        // wanted-able but the repository says it is not configured.
        XCTAssertEqual(config.enabledProviders(from: available), [.password, .apple])
        XCTAssertEqual(config.federatedProviders(from: available), [.apple])
        XCTAssertTrue(config.showsEmailPassword(from: available))
        XCTAssertFalse(config.showsPhone(from: available))
    }

    func testProviderIntersectionDropsUnavailableAndAnonymousMethods() {
        let config = AuthPageConfig()
        let available: Set<AuthProvider> = [.password, .anonymous, .unknown]
        XCTAssertEqual(config.enabledProviders(from: available), [.password])
        XCTAssertTrue(config.federatedProviders(from: available).isEmpty)
    }

    func testProviderOrderIsStableRegardlessOfSetOrder() {
        let config = AuthPageConfig()
        let a: Set<AuthProvider> = [.apple, .phone, .google, .password]
        let b: Set<AuthProvider> = [.password, .google, .apple, .phone]
        XCTAssertEqual(config.enabledProviders(from: a), [.password, .google, .apple, .phone])
        XCTAssertEqual(config.enabledProviders(from: a), config.enabledProviders(from: b))
    }
}
