import AppKitAuth
import AppKitCommon
import AppKitData
import AppKitUI
import FeatureAuth
import SwiftUI

/// `FeatureAuth`'s screens driven by the real `AuthFlow` value — the point of the demo is that the
/// navigation graph is data, so a host can drive it from anywhere (here: from UI state).
struct AuthDemo: View {
    @State private var flow = AuthFlow()
    @State private var form = SignInForm()
    @State private var message: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                screen
                Divider()
                devBar
            }
            .navigationTitle("Auth")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private var screen: some View {
        switch flow.top {
        case .signIn, .none:
            SignInScreen(
                form: form,
                errorMessage: message,
                providers: [.password, .google, .apple],
                onFormChange: { form = $0 },
                onSwitchMode: { mode in
                    if mode == .signUp { _ = flow.apply(.showSignUp) }
                },
                onTogglePasswordVisibility: {},
                onProviderTap: { provider in
                    message = "Provider \(provider) tapped"
                },
                onSubmit: {
                    message = form.email.isEmpty
                        ? AuthErrorMessages.text(for: .invalidEmail)
                        : "Signed in as \(form.email) (demo)"
                    if !form.email.isEmpty { _ = flow.apply(.signedIn) }
                }
            )
        case .signUp:
            SignUpScreen(
                form: SignUpForm(email: form.email),
                errorMessage: message,
                onFormChange: { _ in },
                onSubmit: {
                    _ = flow.apply(.signedIn)
                    message = nil
                },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .forgotPassword:
            ForgotPasswordScreen(
                form: ForgotPasswordForm(email: form.email),
                onFormChange: { _ in },
                onSubmit: {},
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .phoneNumber, .phoneCode, .account:
            // Phones/account are reachable from the dev bar below; rendering them all here would
            // make this file longer than the feature it demos.
            Text("scene: \(String(describing: flow.top))")
                .padding()
        }
    }

    /// Reachability aid: every edge in `AuthGraph` from here, so a broken transition is visible
    /// rather than needing a unit test to notice.
    private var devBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("stack: \(flow.stack.map { String(describing: $0) }.joined(separator: " → "))")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Sign up") { _ = flow.apply(.showSignUp) }
                Button("Forgot") { _ = flow.apply(.showForgotPassword) }
                Button("Phone") { _ = flow.apply(.showPhoneNumber) }
                Button("Account") { _ = flow.apply(.showAccount) }
                Button("Back") { _ = flow.apply(.goBack) }
            }
            .font(.caption)
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
}
