import AppKitUI
import SwiftUI

/// Account creation.
///
/// Android's `SignUpScreen` for the same reason and with the same fields, including the confirmation
/// field: a password typed into a masked field is the one input a user cannot proof-read, so asking
/// for it twice is the only client-side check that catches a typo before the account exists.
///
/// Stateless — the host owns `form` / `passwordVisible` / `isSubmitting` / `errorMessage`.
public struct SignUpScreen: View {
    @Environment(\.appTheme) private var theme

    private let form: SignUpForm
    private let passwordVisible: Bool
    private let isSubmitting: Bool
    private let errorMessage: String?
    private let onFormChange: (SignUpForm) -> Void
    private let onTogglePasswordVisibility: () -> Void
    private let onSubmit: () -> Void
    private let onNavigateBack: () -> Void

    public init(
        form: SignUpForm = SignUpForm(),
        passwordVisible: Bool = false,
        isSubmitting: Bool = false,
        errorMessage: String? = nil,
        onFormChange: @escaping (SignUpForm) -> Void = { _ in },
        onTogglePasswordVisibility: @escaping () -> Void = {},
        onSubmit: @escaping () -> Void,
        onNavigateBack: @escaping () -> Void = {}
    ) {
        self.form = form
        self.passwordVisible = passwordVisible
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
        self.onFormChange = onFormChange
        self.onTogglePasswordVisibility = onTogglePasswordVisibility
        self.onSubmit = onSubmit
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Text("Create account")
                .font(.title3.weight(.semibold))

            emailField
            passwordField
            confirmPasswordField

            AuthMessageText(
                message: authVisibleMessage(
                    validation: form.validationMessage,
                    hasInput: !form.email.isEmpty || !form.password.isEmpty || !form.confirmPassword.isEmpty,
                    error: errorMessage
                )
            )

            AuthSubmitButton(
                title: "Create account",
                busyTitle: "Creating…",
                isBusy: isSubmitting,
                isEnabled: form.canSubmit,
                action: onSubmit
            )

            Button("Back to sign in", action: onNavigateBack)
                .font(.footnote)
                .disabled(isSubmitting)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Create account")
    }

    @ViewBuilder
    private var emailField: some View {
        #if canImport(UIKit)
        emailFieldBase.textContentType(.username)
        #else
        emailFieldBase
        #endif
    }

    private var emailFieldBase: some View {
        TextField("Email", text: Binding(get: { form.email }, set: { value in
            var updated = form
            updated.email = value
            onFormChange(updated)
        }))
        .autocorrectionDisabled()
        .authFieldChrome(theme)
        .disabled(isSubmitting)
    }

    @ViewBuilder
    private var passwordField: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs.value) {
            Group {
                if passwordVisible {
                    TextField("Password", text: passwordBinding)
                        .autocorrectionDisabled()
                } else {
                    SecureField("Password", text: passwordBinding)
                }
            }
            .authFieldChrome(theme)
            .disabled(isSubmitting)

            Button(passwordVisible ? "Hide password" : "Show password", action: onTogglePasswordVisibility)
                .font(.caption)
                .disabled(isSubmitting)
        }
    }

    private var confirmPasswordField: some View {
        Group {
            if passwordVisible {
                TextField("Confirm password", text: confirmBinding)
                    .autocorrectionDisabled()
            } else {
                SecureField("Confirm password", text: confirmBinding)
            }
        }
        .authFieldChrome(theme)
        .disabled(isSubmitting)
    }

    private var passwordBinding: Binding<String> {
        Binding(get: { form.password }, set: { value in
            var updated = form
            updated.password = value
            onFormChange(updated)
        })
    }

    private var confirmBinding: Binding<String> {
        Binding(get: { form.confirmPassword }, set: { value in
            var updated = form
            updated.confirmPassword = value
            onFormChange(updated)
        })
    }
}
