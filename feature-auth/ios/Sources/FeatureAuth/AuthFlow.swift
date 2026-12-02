import AppKitAuth

/// One screen of the account flow.
///
/// The iOS counterpart of Android's `Routes.kt` sealed route types. Two rules carried over
/// verbatim, because they are about what leaks, not about navigation:
///
/// - the code screen only ever carries a **masked** display string (`phoneNumberMasked`), never the
///   real number — Android's route arguments are serialised into the saved-state bundle and into
///   telemetry's `screenView`, and a SwiftUI hosting app can log the same thing;
/// - `verificationID` *is* carried verbatim. It is not a long-lived credential, it is a short-time
///   handle (the provider's verification session expires in about a minute), and the screen has to
///   cope with "that handle is no longer recognised" anyway.
public enum AuthScene: Equatable, Sendable {
    /// Root of the auth graph.
    case signIn
    case signUp
    case forgotPassword
    case phoneNumber
    case phoneCode(verificationID: String, phoneNumberMasked: String)
    /// ⚠️ Deliberately **outside** the auth graph (Android's `AccountRoute` sits beside the nested
    /// graph for the same reason): signing in clears the whole graph, so a page that only makes
    /// sense *after* signing in must not be inside it.
    case account
}

/// Everything that can move the flow. One enum instead of six `onX` closures, so the legal
/// transitions are a table a test can walk.
public enum AuthAction: Equatable, Sendable {
    case showSignUp
    case showForgotPassword
    case showPhoneNumber
    /// The provider accepted the number and started a verification session.
    case codeSent(verificationID: String, phoneNumberMasked: String)
    /// Open the signed-in account page (only meaningful outside the auth graph).
    case showAccount
    case dismissAccount
    case goBack
    /// A session exists now. Clears the graph — Android's
    /// `popUpTo(AuthGraphRoute) { inclusive = true }`.
    case signedIn
    /// No session any more. Resets to the root — the single clearing path
    /// (`AuthSessionHost`'s job on Android).
    case signedOut
}

/// The legal edges of the flow — the declarative half of `authGraph()`.
///
/// Kept as a table rather than as `if`s inside `AuthFlow.apply` so "can this screen reach that
/// one?" is answerable without executing anything, and so an illegal transition is a *no-op*
/// instead of a corrupt stack. That is the property the tests pin: a stray "code sent" from the
/// forgot-password screen must not push a verification screen.
public enum AuthGraph {
    /// `scene == nil` means "outside the auth graph" (the host is showing its own content and the
    /// stack is empty) — the only state from which the account page can be opened. `depth` is the stack
    /// height, which is what tells a real back (two or more scenes) from a back tap at the root.
    public static func canApply(_ action: AuthAction, at scene: AuthScene?, depth: Int = 1) -> Bool {
        switch action {
        // Session-level actions are legal from anywhere: a token can expire while the user is
        // sitting on any screen, and both of these reset (not push) the stack.
        case .signedIn, .signedOut:
            return true

        case .goBack:
            // At the root there is nothing to go back to: leaving the auth graph is `signedIn`, and
            // "the user came from outside" is the host's navigation, not this flow's. Popping the root
            // would silently strand an empty stack that means "signed in".
            return depth > 1

        case .showSignUp, .showForgotPassword, .showPhoneNumber:
            return scene == .signIn

        case .codeSent:
            return scene == .phoneNumber

        case .showAccount:
            return scene == nil

        case .dismissAccount:
            return scene == .account
        }
    }

    /// The scenes a user can *reach* from `scene` with a forward action.
    ///
    /// Listed as `(action, scene)` pairs rather than as a `[AuthScene]` because every forward edge
    /// but one lands on a value-free scene: `codeSent` is the only transition that carries data, and
    /// inventing placeholders for its associated values would make this table lie.
    public static func forwardEdges(from scene: AuthScene?) -> [(AuthAction, AuthScene)] {
        guard scene == .signIn else { return [] }
        return [
            (.showSignUp, .signUp),
            (.showForgotPassword, .forgotPassword),
            (.showPhoneNumber, .phoneNumber),
        ]
    }
}

/// The account flow as a **value**: a stack of scenes plus the transitions `AuthGraph` allows.
///
/// Stateless in the SwiftUI sense — the host holds one of these (in `@State` or its own store) and
/// swaps it on every interaction. That is the iOS replacement for Android's `NavHost`, and it has
/// the property `NavHost` does not: the whole navigation state is `Equatable`, so a host can
/// persist it, snapshot it, or assert on it.
///
/// An **empty** stack means "the auth graph is not showing" — the host renders its own content
/// (home), which is also where the account page may be opened from.
public struct AuthFlow: Equatable, Sendable {
    /// Bottom-most scene is the root; the last element is what is on screen.
    public private(set) var stack: [AuthScene]

    public init(stack: [AuthScene] = [.signIn]) {
        self.stack = stack
    }

    /// `nil` when the host owns the screen.
    public var top: AuthScene? { stack.last }

    /// `true` while a sign-in/sign-up/etc. screen is showing (i.e. not the host's own content).
    public var isPresentingAuthGraph: Bool { !stack.isEmpty }

    /// Applies `action` if `AuthGraph` allows it from the current top, otherwise does nothing.
    @discardableResult
    public mutating func apply(_ action: AuthAction) -> Bool {
        guard AuthGraph.canApply(action, at: top, depth: stack.count) else { return false }
        switch action {
        case .showSignUp:
            push(.signUp)
        case .showForgotPassword:
            push(.forgotPassword)
        case .showPhoneNumber:
            push(.phoneNumber)
        case let .codeSent(verificationID, phoneNumberMasked):
            push(
                .phoneCode(
                    verificationID: verificationID,
                    phoneNumberMasked: phoneNumberMasked
                )
            )
        case .showAccount:
            // The account page is a sibling of the graph, so opening it starts a fresh, single-entry
            // stack rather than remembering auth screens the user has already left behind.
            stack = [.account]
        case .dismissAccount:
            stack = []
        case .goBack:
            pop()
        case .signedIn:
            stack = []
        case .signedOut:
            stack = [.signIn]
        }
        return true
    }

    public mutating func push(_ scene: AuthScene) {
        stack.append(scene)
    }

    @discardableResult
    public mutating func pop() -> AuthScene? {
        stack.popLast()
    }

    /// Back to the root of the auth graph (not to the host's content — that is `signedIn`).
    public mutating func popToRoot() {
        guard let root = stack.first else { return }
        stack = [root]
    }
}
