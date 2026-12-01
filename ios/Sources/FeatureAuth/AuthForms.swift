import Foundation

/// The single email check every auth form shares.
///
/// Deliberately loose: the only reliable validator is the backend's, and an aggressive regex
/// rejects valid addresses (plus-addressing, new TLDs, unicode local parts). What this catches is
/// the obvious typo, so the user doesn't spend a round trip to learn it. Extracted instead of
/// inlined so the three forms that need it cannot drift apart.
public enum EmailRule {
    public static func message(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter your email address." }
        guard trimmed.contains("@"), trimmed.contains("."), !trimmed.hasPrefix("@"), !trimmed.hasSuffix(".") else {
            return "That email address doesn't look right."
        }
        return nil
    }
}

/// The sign-in form's local validation.
///
/// Client-side validation only — it never substitutes for the backend's answer, it just stops an
/// obviously-invalid request from being sent. Kept as a value type so the rules are testable; the
/// Android module keeps the same logic in its ViewModel, where it needs an instrumentation test to
/// reach.
public struct SignInForm: Equatable {
    public enum Mode: String, CaseIterable, Sendable {
        case signIn
        case signUp
    }

    /// Retained for source compatibility with the single-screen form (this module used to render
    /// sign-in and sign-up in one view). The dedicated `SignUpScreen` uses `SignUpForm`, which also
    /// validates the confirmation field; this property now only picks the password-strength rule and
    /// the primary button's label.
    public var mode: Mode
    public var email: String
    public var password: String

    public init(mode: Mode = .signIn, email: String = "", password: String = "") {
        self.mode = mode
        self.email = email
        self.password = password
    }

    /// `nil` when the form may be submitted.
    public var validationMessage: String? {
        if let emailMessage = EmailRule.message(for: email) { return emailMessage }
        if password.isEmpty { return "Enter your password." }
        if mode == .signUp, password.count < SignUpForm.minimumPasswordLength {
            return "Use at least \(SignUpForm.minimumPasswordLength) characters."
        }
        return nil
    }

    public var canSubmit: Bool { validationMessage == nil }
}

/// Account creation: email, password, and the confirmation field Android's `SignUpScreen` has.
public struct SignUpForm: Equatable {
    public static let minimumPasswordLength = 8

    public var email: String
    public var password: String
    public var confirmPassword: String

    public init(email: String = "", password: String = "", confirmPassword: String = "") {
        self.email = email
        self.password = password
        self.confirmPassword = confirmPassword
    }

    public var passwordsMatch: Bool { password == confirmPassword }

    public var validationMessage: String? {
        if let emailMessage = EmailRule.message(for: email) { return emailMessage }
        if password.isEmpty { return "Choose a password." }
        if password.count < Self.minimumPasswordLength {
            return "Use at least \(Self.minimumPasswordLength) characters."
        }
        if !passwordsMatch { return "Passwords don't match." }
        return nil
    }

    public var canSubmit: Bool { validationMessage == nil }
}

/// "Send me a reset link" — the only field is the address, and the success state is `emailSent`
/// (owned by the host), not part of the form: once the mail is out the form has nothing left to
/// validate.
public struct ForgotPasswordForm: Equatable {
    public var email: String

    public init(email: String = "") {
        self.email = email
    }

    public var validationMessage: String? { EmailRule.message(for: email) }

    public var canSubmit: Bool { validationMessage == nil }
}

/// Phone number entry.
///
/// ⚠️ Must already be E.164 (`"+14155552671"`): this module deliberately ships no country-code
/// picker (Android's screen makes the same cut). A picker is a UI concern orthogonal to the auth
/// plumbing this module exists to provide, and getting one wrong is worse than not having one.
public struct PhoneNumberForm: Equatable {
    /// `"+"` plus enough digits to be a real number. Matches Android's `MIN_E164_LENGTH` check
    /// (`phoneNumber.length > 8`), kept identical so the two platforms agree on "is this typable".
    public static let minimumLength = 9

    public var phoneNumber: String

    public init(phoneNumber: String = "") {
        self.phoneNumber = phoneNumber
    }

    public var validationMessage: String? {
        let trimmed = phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter your phone number." }
        guard trimmed.hasPrefix("+") else { return "Include the country code, starting with +." }
        guard trimmed.count >= Self.minimumLength else { return "That number looks too short." }
        guard trimmed.dropFirst().allSatisfy({ $0.isNumber || $0 == " " || $0 == "-" }) else {
            return "Use digits only, with a leading +."
        }
        return nil
    }

    public var canSubmit: Bool { validationMessage == nil }

    /// The masked form that may leave this screen (into a route argument, a telemetry event, a log
    /// line). The real number stays in the host's memory.
    public var maskedPhoneNumber: String {
        maskPhoneNumber(phoneNumber)
    }
}

/// The verification-code screen's form.
///
/// `resendSecondsRemaining` is a **value**, not a timer: the host owns the countdown (Android's
/// ViewModel does the same) so the screen has no internal state and a screenshot is deterministic.
public struct PhoneCodeForm: Equatable {
    public static let defaultCodeLength = 6
    public static let defaultResendCooldownSeconds = 60

    public var phoneNumberMasked: String
    public var code: String
    public var codeLength: Int
    public var resendSecondsRemaining: Int

    public init(
        phoneNumberMasked: String = "",
        code: String = "",
        codeLength: Int = PhoneCodeForm.defaultCodeLength,
        resendSecondsRemaining: Int = PhoneCodeForm.defaultResendCooldownSeconds
    ) {
        self.phoneNumberMasked = phoneNumberMasked
        self.code = code
        self.codeLength = codeLength
        self.resendSecondsRemaining = resendSecondsRemaining
    }

    /// Digits only, truncated to `codeLength` — the same normalisation Android's `onCodeChange`
    /// applies, so a pasted `" 123-456 "` still verifies.
    public static func sanitized(_ raw: String, codeLength: Int = PhoneCodeForm.defaultCodeLength) -> String {
        String(raw.filter(\.isNumber).prefix(codeLength))
    }

    /// Returns the form with `raw` sanitised into `code`. Callers assign the result back, which is
    /// how "the field only ever contains digits" is enforced without a mutable binding.
    public func accepting(_ raw: String) -> PhoneCodeForm {
        var updated = self
        updated.code = Self.sanitized(raw, codeLength: codeLength)
        return updated
    }

    public var isComplete: Bool { code.count == codeLength }

    /// Submitting is allowed as soon as the code is the right length — Android auto-submits at that
    /// point, and requiring a separate tap as well would be the only difference between the two.
    public var canSubmit: Bool { isComplete }

    public var canResend: Bool { resendSecondsRemaining == 0 }
}

/// `"+14155552671"` → `"+••••••••2671"`.
///
/// Keeps the leading `+` and the last four digits. Mirrors Android's `maskPhoneNumber` digit for
/// digit (including the fact that the country code's digits are masked too) so a support engineer
/// reading a log from either platform sees the same thing.
public func maskPhoneNumber(_ e164: String) -> String {
    let visibleSuffixLength = 4
    if e164.count <= visibleSuffixLength + 1 { return e164 }
    let visibleSuffix = e164.suffix(visibleSuffixLength)
    let maskedLength = max(0, e164.count - visibleSuffixLength - 1)
    return "+" + String(repeating: "•", count: maskedLength) + visibleSuffix
}
