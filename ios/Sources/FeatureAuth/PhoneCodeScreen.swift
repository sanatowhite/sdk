import AppKitUI
import SwiftUI

/// Verification-code entry.
///
/// The masked number and the countdown are both **values**: the host owns the countdown (Android's
/// `PhoneCodeViewModel` does, for the same reason — a timer inside the view makes a screenshot
/// depend on when it was taken) and the real number never reaches this screen.
///
/// `onCodeChange` receives a whole `PhoneCodeForm`, already sanitised by
/// `PhoneCodeForm.accepting(_:)`. Doing the digits-only rule here instead of at every call site is
/// what keeps a pasted `" 123-456 "` from being rejected by the backend.
public struct PhoneCodeScreen: View {
    @Environment(\.appTheme) private var theme

    private let form: PhoneCodeForm
    private let isVerifying: Bool
    private let errorMessage: String?
    private let onCodeChange: (PhoneCodeForm) -> Void
    private let onResend: () -> Void
    private let onNavigateBack: () -> Void

    public init(
        form: PhoneCodeForm = PhoneCodeForm(),
        isVerifying: Bool = false,
        errorMessage: String? = nil,
        onCodeChange: @escaping (PhoneCodeForm) -> Void = { _ in },
        onResend: @escaping () -> Void = {},
        onNavigateBack: @escaping () -> Void = {}
    ) {
        self.form = form
        self.isVerifying = isVerifying
        self.errorMessage = errorMessage
        self.onCodeChange = onCodeChange
        self.onResend = onResend
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Text("Enter the code")
                .font(.title3.weight(.semibold))
            Text("We sent a \(form.codeLength)-digit code to \(form.phoneNumberMasked).")
                .font(.subheadline)
                .foregroundStyle(theme.onSurfaceMuted)

            codeField

            if isVerifying {
                ProgressView().controlSize(.small)
            }

            AuthMessageText(message: errorMessage)

            Button(
                form.canResend ? "Send a new code" : "Send a new code in \(form.resendSecondsRemaining)s",
                action: onResend
            )
            .font(.footnote)
            .disabled(!form.canResend || isVerifying)

            Button("Use a different number", action: onNavigateBack)
                .font(.footnote)
                .disabled(isVerifying)

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Verification code")
    }

    @ViewBuilder
    private var codeField: some View {
        #if canImport(UIKit)
        codeFieldBase.keyboardType(.numberPad)
        #else
        codeFieldBase
        #endif
    }

    private var codeFieldBase: some View {
        TextField("Code", text: Binding(
            get: { form.code },
            set: { onCodeChange(form.accepting($0)) }
        ))
        .autocorrectionDisabled()
        .authFieldChrome(theme)
        .disabled(isVerifying)
    }
}
