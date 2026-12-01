import AppKitAuth
import AppKitCommon
import AppKitUI
import SwiftUI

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
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter your email address." }
        // Deliberately loose: the only reliable check is the backend's, and an aggressive regex
        // rejects valid addresses (plus-addressing, new TLDs).
        guard trimmed.contains("@"), trimmed.contains("."), !trimmed.hasPrefix("@"), !trimmed.hasSuffix(".") else {
            return "That email address doesn't look right."
        }
        if password.isEmpty { return "Enter your password." }
        if mode == .signUp, password.count < 8 { return "Use at least 8 characters." }
        return nil
    }

    public var canSubmit: Bool { validationMessage == nil }
}

/// The sign-in page.
///
/// **Stateless** — `@State` is unusable under a Command Line Tools toolchain (the SwiftUI macros
/// ship only with full Xcode), so the host owns `form` / `isSubmitting` / `errorMessage` and passes
/// them in. This is the single entry view rather than the Android module's six screens + nav graph;
/// the differences list in `ios/README.md` says so explicitly.
public struct SignInScreen: View {
    @Environment(\.appTheme) private var theme

    private let form: SignInForm
    private let isSubmitting: Bool
    private let errorMessage: String?
    private let onFormChange: (SignInForm) -> Void
    private let onSubmit: () -> Void
    private let onSwitchMode: (SignInForm.Mode) -> Void

    public init(
        form: SignInForm = SignInForm(),
        isSubmitting: Bool = false,
        errorMessage: String? = nil,
        onFormChange: @escaping (SignInForm) -> Void = { _ in },
        onSwitchMode: @escaping (SignInForm.Mode) -> Void = { _ in },
        onSubmit: @escaping () -> Void
    ) {
        self.form = form
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
        self.onFormChange = onFormChange
        self.onSwitchMode = onSwitchMode
        self.onSubmit = onSubmit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Picker(
                "Mode",
                selection: Binding(get: { form.mode }, set: onSwitchMode)
            ) {
                Text("Sign in").tag(SignInForm.Mode.signIn)
                Text("Create account").tag(SignInForm.Mode.signUp)
            }
            .pickerStyle(.segmented)

            emailField
            passwordField

            if let message = form.validationMessage ?? errorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(theme.danger)
            }

            Button(action: onSubmit) {
                Text(isSubmitting ? "Please wait…" : (form.mode == .signIn ? "Sign in" : "Create account"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!form.canSubmit || isSubmitting)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Account")
    }

    // `textContentType` is a UIKit-only autofill hint; on macOS the initializer is macOS 14+, which
    // is above this package's floor. The `#if` keeps the hint where it actually helps (iOS) without
    // raising the macOS deployment target for a cosmetic affordance.
    @ViewBuilder
    private var emailField: some View {
        #if canImport(UIKit)
        emailFieldBase.textContentType(.emailAddress)
        #else
        emailFieldBase
        #endif
    }

    private var emailFieldBase: some View {
        TextField(
            "Email",
            text: Binding(
                get: { form.email },
                set: { value in
                    var updated = form
                    updated.email = value
                    onFormChange(updated)
                }
            )
        )
        .autocorrectionDisabled()
        .padding(AppSpacing.s.value)
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
    }

    @ViewBuilder
    private var passwordField: some View {
        #if canImport(UIKit)
        passwordFieldBase.textContentType(form.mode == .signUp ? .newPassword : .password)
        #else
        passwordFieldBase
        #endif
    }

    private var passwordFieldBase: some View {
        SecureField(
            "Password",
            text: Binding(
                get: { form.password },
                set: { value in
                    var updated = form
                    updated.password = value
                    onFormChange(updated)
                }
            )
        )
        .padding(AppSpacing.s.value)
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
    }
}

/// Applies a repository result to the form's error surface.
///
/// Extracted so a host's thin wrapper (and this module's own tests) don't each re-derive how an
/// `AuthError` becomes a string.
public enum SignInResultMapper {
    public static func message(for result: AppResult<AuthUser>) -> String? {
        switch result {
        case .success:
            return nil
        case let .failure(error):
            if let authError = error as? AuthError {
                // A cancelled sheet is not an error the user needs to read.
                if authError.kind == .cancelled { return nil }
                return authError.localizedDescription
            }
            return error.localizedDescription
        }
    }
}
