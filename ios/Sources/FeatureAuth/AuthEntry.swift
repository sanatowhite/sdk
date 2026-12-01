import AppKitAuth
import Foundation

/// What the host's root view should show before any session exists.
///
/// The `.resolving` case is the whole point: `AuthState.unknown` means "we have not read the
/// persisted session yet", which is **not** "signed out". Collapsing the two flashes a sign-in form
/// for one frame on every cold start of a signed-in user — Android's `:core-auth` gives `unknown` to
/// its `AuthState` for exactly this reason, and `AuthEntryViewModel.signInRequired: StateFlow<Boolean?>`
/// uses `null` for it.
public enum AuthGate: Equatable, Sendable {
    /// Unknown still — show a splash/placeholder, not the sign-in form and not the content.
    case resolving
    case requiresSignIn
    case signedIn

    /// `true` only when the host may render the signed-in UI. `nil`-ish states never do.
    public var mayShowContent: Bool { self == .signedIn }

    /// `true` only when the host may render the sign-in flow.
    public var requiresAuthGraph: Bool { self == .requiresSignIn }
}

/// The cold-start gate decision, plus the timeout fallback.
///
/// Mirrors Android's `AuthEntryViewModel`:
///
/// - `gate(for:)` is the happy path — one `AuthState` in, one gate out;
/// - `gateAfterSplashTimeout(for:)` is what the host uses when the session restore takes too long.
///   It resolves **unknown to `requiresSignIn`**, not to `signedIn`, and that asymmetry is
///   deliberate: guessing "sign in" when a session actually exists costs one extra frame (the sign-in
///   screen observes the same `AuthState` and the host navigates away the moment it flips), while
///   guessing "signed in" when there is no session strands the user on a screen that needs a session
///   it does not have, with nothing to self-correct it.
public enum AuthEntryPolicy {
    /// Android's `SPLASH_TIMEOUT_MILLIS`.
    public static let splashTimeout: TimeInterval = 1.5

    public static func gate(for state: AuthState) -> AuthGate {
        switch state {
        case .unknown: return .resolving
        case .signedOut: return .requiresSignIn
        case .signedIn: return .signedIn
        }
    }

    public static func gateAfterSplashTimeout(for state: AuthState) -> AuthGate {
        switch state {
        case .unknown: return .requiresSignIn
        case let resolved: return gate(for: resolved)
        }
    }

    /// Where the flow starts once the gate has resolved. `nil` = the host shows its own content.
    ///
    /// Starting the flow from `requiresSignIn` at `.signIn` (not `.signUp`, not `.account`) is the
    /// only choice that can be self-corrected by pressing back: the root is the graph's anchor.
    public static func initialFlow(for gate: AuthGate) -> AuthFlow {
        switch gate {
        case .resolving, .requiresSignIn: return AuthFlow(stack: [.signIn])
        case .signedIn: return AuthFlow(stack: [])
        }
    }
}

/// Detects a genuine `signedIn → signedOut` **transition**.
///
/// Android does this inside `AuthSessionHost`'s ViewModel with `runningFold`; here it is a pure
/// function so the distinction it exists for is testable without a view:
///
/// - a fresh install produces `unknown → signedOut`, which is **not** a transition worth reacting
///   to — treating it as one would fire a redundant navigation while the sign-in flow is already
///   the start destination (and a spurious `screenView` report);
/// - only "was signed in, is now signed out" is a sign-out.
public enum AuthSessionTransition {
    /// `nil` when `current` is not a sign-out transition.
    public static func reason(from previous: AuthState, to current: AuthState) -> SignOutReason? {
        guard case .signedIn = previous, case let .signedOut(reason) = current else { return nil }
        return reason
    }
}
