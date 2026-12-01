import AppKitAuth
import AppKitCommon
import AppKitUI
import SwiftUI

/// The sign-in page — stateless, like every screen in this package.
///
/// `@State` is unusable under a Command Line Tools toolchain (the SwiftUI macros ship only with full
/// Xcode), so the host owns `form` / `passwordVisible` / `inProgress` / `errorMessage` and passes
/// them in. This is the same Screen/Route split Android's `:feature-auth` uses, minus Hilt.
///
/// `providers` is the **already intersected** result of `AuthPageConfig.enabledProviders(from:)` and
/// `AuthRepository.availableProviders()`: this view must not know whether Google is configured or
/// whether Apple sign-in is entitled. It renders the email/password block only when `.password` is
/// present, the two federated buttons only when `.google`/`.apple` are, and the phone link only when
/// `.phone` is — which is what makes "the host turned Apple off" a data change, not a code change.
///
/// Navigation is expressed as closures (`onNavigateToSignUp`, `onNavigateToForgotPassword`,
/// `onNavigateToPhone`); the screen never holds a router. `AuthFlow`'s actions map onto them 1:1.
public struct SignInScreen: View {
    @Environment(\.appTheme) private var theme

    private let form: SignInForm
    private let passwordVisible: Bool
    private let providers: [AuthProvider]
    private let isSubmitting: Bool
    private let inProgress: AuthProvider?
    private let errorMessage: String?
    private let onFormChange: (SignInForm) -> Void
    private let onSwitchMode: (SignInForm.Mode) -> Void
    private let onTogglePasswordVisibility: () -> Void
    private let onProviderTap: (AuthProvider) -> Void
    private let onNavigateToForgotPassword: () -> Void
    private let onNavigateToPhone: () -> Void
    private let onSubmit: () -> Void

    public init(
        form: SignInForm = SignInForm(),
        isSubmitting: Bool = false,
        errorMessage: String? = nil,
        providers: [AuthProvider] = [.password],
        passwordVisible: Bool = false,
        inProgress: AuthProvider? = nil,
        onFormChange: @escaping (SignInForm) -> Void = { _ in },
        onSwitchMode: @escaping (SignInForm.Mode) -> Void = { _ in },
        onTogglePasswordVisibility: @escaping () -> Void = {},
        onProviderTap: @escaping (AuthProvider) -> Void = { _ in },
        onNavigateToForgotPassword: @escaping () -> Void = {},
        onNavigateToPhone: @escaping () -> Void = {},
        onSubmit: @escaping () -> Void
    ) {
        self.form = form
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
        self.providers = providers
        self.passwordVisible = passwordVisible
        self.inProgress = inProgress
        self.onFormChange = onFormChange
        self.onSwitchMode = onSwitchMode
        self.onTogglePasswordVisibility = onTogglePasswordVisibility
        self.onProviderTap = onProviderTap
        self.onNavigateToForgotPassword = onNavigateToForgotPassword
        self.onNavigateToPhone = onNavigateToPhone
        self.onSubmit = onSubmit
    }

    /// One spinner at a time: a provider button spinning means everything else is inert.
    private var isBusy: Bool { inProgress != nil || isSubmitting }

    private var showsEmailPassword: Bool { providers.contains(.password) }
    private var federatedProviders: [AuthProvider] { providers.filter { $0 == .google || $0 == .apple } }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.m.value) {
            Text("Sign in")
                .font(.title3.weight(.semibold))

            if showsEmailPassword {
                emailField
                passwordField

                AuthMessageText(
                    message: authVisibleMessage(
                        validation: form.validationMessage,
                        hasInput: !form.email.isEmpty || !form.password.isEmpty,
                        error: errorMessage
                    )
                )

                AuthSubmitButton(
                    title: form.mode == .signIn ? "Sign in" : "Create account",
                    busyTitle: "Signing in…",
                    isBusy: isSubmitting || inProgress == .password,
                    isEnabled: form.canSubmit,
                    action: onSubmit
                )

                HStack(spacing: AppSpacing.s.value) {
                    Button("Create account") { onSwitchMode(.signUp) }
                        .disabled(isBusy)
                    Spacer(minLength: 0)
                    Button("Forgot password?") { onNavigateToForgotPassword() }
                        .disabled(isBusy)
                }
                .font(.footnote)
            } else {
                // No email/password provider: the failure is the only thing that can appear here
                // (e.g. the last federated attempt failed), so it must not be swallowed.
                AuthMessageText(message: errorMessage)
            }

            if !federatedProviders.isEmpty {
                Divider()
                ForEach(federatedProviders, id: \.self) { provider in
                    AuthSecondaryButton(
                        title: AuthProviderLabel.text(for: provider),
                        isBusy: inProgress == provider,
                        isEnabled: !isBusy || inProgress == provider,
                        action: { onProviderTap(provider) }
                    )
                }
            }

            if providers.contains(.phone) {
                Button("Use my phone number") { onNavigateToPhone() }
                    .font(.footnote)
                    .disabled(isBusy)
            }

            Spacer()
        }
        .padding(AppSpacing.m.value)
        .navigationTitle("Account")
    }

    // `textContentType` is a UIKit-only autofill hint; on macOS the initializer is macOS 14+, which is
    // above this package's floor. The `#if` keeps the hint where it actually helps (iOS) without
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
        TextField("Email", text: Binding(get: { form.email }, set: { value in
            var updated = form
            updated.email = value
            onFormChange(updated)
        }))
        .autocorrectionDisabled()
        .authFieldChrome(theme)
        .disabled(isBusy)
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
            .disabled(isBusy)

            // A text toggle rather than an eye icon: the icon set is an extra dependency for one
            // glyph, and a label is also what VoiceOver reads out.
            Button(passwordVisible ? "Hide password" : "Show password", action: onTogglePasswordVisibility)
                .font(.caption)
                .disabled(isBusy)
        }
    }

    private var passwordBinding: Binding<String> {
        Binding(get: { form.password }, set: { value in
            var updated = form
            updated.password = value
            onFormChange(updated)
        })
    }
}
