import AppKitAuth
import AppKitUI
import SwiftUI

/// Shared chrome for the auth screens' text fields.
///
/// Six screens each need "a field that looks like the rest of AppKit": one modifier instead of six
/// copies, and the copy is what drifts first when a layout is tweaked on one screen only.
extension View {
    func authFieldChrome(_ theme: AppTheme) -> some View {
        padding(AppSpacing.s.value)
            .background(theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
    }
}

/// The one-line error surface. `nil` renders nothing (that is how "no error" and "cancelled" both
/// arrive here).
struct AuthMessageText: View {
    @Environment(\.appTheme) private var theme

    let message: String?

    var body: some View {
        if let message {
            Text(message)
                .font(.footnote)
                .foregroundStyle(theme.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Which message a form should show right now.
///
/// Client-side validation is only worth showing once the user has started typing — an untouched form
/// that already shouts "Enter your email address." reads as a broken page. A backend error always wins:
/// it is the answer to something the user actually submitted.
func authVisibleMessage(validation: String?, hasInput: Bool, error: String?) -> String? {
    error ?? (hasInput ? validation : nil)
}

/// A primary action that shows a spinner in place of its label while busy.
///
/// `isBusy` is separate from `isEnabled` because "disabled because the form is incomplete" and
/// "disabled because the request is in flight" must not look the same to the user.
struct AuthSubmitButton: View {
    let title: String
    let busyTitle: String
    let isBusy: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.s.value) {
                if isBusy { ProgressView().controlSize(.small) }
                Text(isBusy ? busyTitle : title)
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!isEnabled || isBusy)
    }
}

/// A secondary (outlined) action, used for the federated providers and sign-out.
struct AuthSecondaryButton: View {
    let title: String
    let isBusy: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.s.value) {
                if isBusy { ProgressView().controlSize(.small) }
                Text(title)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(!isEnabled || isBusy)
    }
}

/// Display name for a sign-in method, so the buttons and the tests agree on the words.
enum AuthProviderLabel {
    static func text(for provider: AuthProvider) -> String {
        switch provider {
        case .google: return "Continue with Google"
        case .apple: return "Continue with Apple"
        case .password: return "Continue with email"
        case .phone: return "Continue with phone"
        case .anonymous: return "Continue anonymously"
        case .unknown: return "Continue"
        }
    }
}
