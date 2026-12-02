import AppKitUI
import SwiftUI

/// Phone-number entry.
///
/// ⚠️ **Capability gap, deliberately visible here**: `AppKitAuth`'s `AuthRepository` has no
/// `signInWithPhoneNumber` / `confirmPhoneVerificationCode` pair (Android's `:core-auth` does), so this
/// screen cannot call the repository itself. It stays fully functional anyway: `onSubmit` hands the
/// validated E.164 string to the host, which is the only place that can own an SMS-verification
/// session. When the capability layer grows those two methods, the screens do not change — only the
/// host's composition root does. See `docs/ios-architecture.md`'s differences list.
///
/// No country-code picker on purpose (Android's screen cuts the same corner): a picker is a large UI
/// concern that has nothing to do with the auth plumbing this module exists to provide, and a wrong
/// picker is worse than none. The field expects a full E.164 number and says so.
public struct PhoneNumberScreen: View {
    @Environment(\.appTheme) private var theme

    private let form: PhoneNumberForm
    private let isSubmitting: Bool
    private let errorMessage: String?
    private let onFormChange: (PhoneNumberForm) -> Void
    private let onSubmit: (String) -> Void
    private let onNavigateBack: () -> Void

    public init(
        form: PhoneNumberForm = PhoneNumberForm(),
        isSubmitting: Bool = false,
        errorMessage: String? = nil,
        onFormChange: @escaping (PhoneNumberForm) -> Void = { _ in },
        onSubmit: @escaping (String) -> Void,
        onNavigateBack: @escaping () -> Void = {}
    ) {
        self.form = form
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
        self.onFormChange = onFormChange
        self.onSubmit = onSubmit
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Text("Sign in with your phone")
                .font(.title3.weight(.semibold))
            Text("Include the country code, for example +1 415 555 2671.")
                .font(.subheadline)
                .foregroundStyle(theme.onSurfaceMuted)

            phoneField

            AuthMessageText(
                message: authVisibleMessage(
                    validation: form.validationMessage,
                    hasInput: !form.phoneNumber.isEmpty,
                    error: errorMessage
                )
            )

            AuthSubmitButton(
                title: "Send code",
                busyTitle: "Sending…",
                isBusy: isSubmitting,
                isEnabled: form.canSubmit,
                action: { onSubmit(form.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)) }
            )

            Button("Back to sign in", action: onNavigateBack)
                .font(.footnote)
                .disabled(isSubmitting)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Phone number")
    }

    // `keyboardType` is a SwiftUI API that only exists on UIKit platforms (it takes a
    // `UIKeyboardType`), so it cannot be applied unconditionally in a package that also builds for
    // macOS.
    @ViewBuilder
    private var phoneField: some View {
        #if canImport(UIKit)
        phoneFieldBase
            .keyboardType(.phonePad)
            .textContentType(.telephoneNumber)
        #else
        phoneFieldBase
        #endif
    }

    private var phoneFieldBase: some View {
        TextField("+14155552671", text: Binding(get: { form.phoneNumber }, set: { value in
            var updated = form
            updated.phoneNumber = value
            onFormChange(updated)
        }))
        .autocorrectionDisabled()
        .authFieldChrome(theme)
        .disabled(isSubmitting)
    }
}
