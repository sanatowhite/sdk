import AppKitUI
import SwiftUI

/// "Forgot password" — request a reset link.
///
/// After a successful send there is nothing more to do on this screen, so it swaps to the
/// confirmation copy rather than staying on a form that would let the user fire the same mail again
/// (Android's `ForgotPasswordScreen` does the same with `emailSent`). The flag comes in as a
/// parameter: whether the mail went out is the host's fact, not this view's.
public struct ForgotPasswordScreen: View {
    @Environment(\.appTheme) private var theme

    private let form: ForgotPasswordForm
    private let emailSent: Bool
    private let isSubmitting: Bool
    private let errorMessage: String?
    private let onFormChange: (ForgotPasswordForm) -> Void
    private let onSubmit: () -> Void
    private let onNavigateBack: () -> Void

    public init(
        form: ForgotPasswordForm = ForgotPasswordForm(),
        emailSent: Bool = false,
        isSubmitting: Bool = false,
        errorMessage: String? = nil,
        onFormChange: @escaping (ForgotPasswordForm) -> Void = { _ in },
        onSubmit: @escaping () -> Void,
        onNavigateBack: @escaping () -> Void = {}
    ) {
        self.form = form
        self.emailSent = emailSent
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
        self.onFormChange = onFormChange
        self.onSubmit = onSubmit
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            if emailSent {
                Text("Check your email")
                    .font(.title3.weight(.semibold))
                Text("If an account exists for that address, a reset link is on its way. The link expires in about an hour.")
                    .font(.subheadline)
                    .foregroundStyle(theme.onSurfaceMuted)
            } else {
                Text("Reset your password")
                    .font(.title3.weight(.semibold))
                Text("Enter the email address you signed up with and we'll send you a reset link.")
                    .font(.subheadline)
                    .foregroundStyle(theme.onSurfaceMuted)

                emailField

                AuthMessageText(
                    message: authVisibleMessage(
                        validation: form.validationMessage,
                        hasInput: !form.email.isEmpty,
                        error: errorMessage
                    )
                )

                AuthSubmitButton(
                    title: "Send reset link",
                    busyTitle: "Sending…",
                    isBusy: isSubmitting,
                    isEnabled: form.canSubmit,
                    action: onSubmit
                )
            }

            Button("Back to sign in", action: onNavigateBack)
                .font(.footnote)
                .disabled(isSubmitting)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Reset password")
    }

    @ViewBuilder
    private var emailField: some View {
        #if canImport(UIKit)
        emailFieldBase.textContentType(.emailAddress)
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
}
