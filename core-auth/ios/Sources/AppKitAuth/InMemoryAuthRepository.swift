import AppKitCommon
import Foundation

/// A **working**, in-memory `AuthRepository` — for previews, UI tests and demos.
///
/// Before this existed, every host that wanted to render a signed-in screen had to hand-write all
/// ~13 `AuthRepository` methods; `FeatureAuth`'s docs and this module's own "没测到的" list both
/// described "the module has no testable implementation, its semantics live only in prose" as the
/// biggest gap here. This type encodes those semantics, so a fake cannot quietly disagree with them.
///
/// ⚠️ **Not a production backend.** Accounts and tokens are held in memory in plain text: nothing
/// here touches the keychain (that is `KeychainTokenStore`), the network, or a real clock. Every
/// token is `token` verbatim and never expires; kill the process and everything is gone. Production
/// hosts write their own `AuthRepository` over a vendor backend (`../README.md` — "vendor 实现的唯一
/// 合法位置") or, on Android, use `:auth-firebase`.
///
/// Rules it implements, matching this module's documentation (each is pinned by a test in
/// `core-auth/ios/Tests/AppKitAuthTests/InMemoryAuthRepositoryTests.swift`):
///
/// 1. The initial state is `.unknown`, **never** `.signedOut` — the latter makes a cold-start screen
///    flash a sign-in form while a session would still be restoring. Passing `initialUser` starts
///    `.signedIn` instead; there is deliberately no way to start signed out.
/// 2. A wrong password and an unknown account both fail with `.invalidCredentials`, so the two are
///    indistinguishable (the neutral answer a backend with email-enumeration protection gives). An
///    account that exists but has not confirmed its email fails with `.emailNotVerified` — the
///    password was *not* wrong.
/// 3. `signUp` creates the account **unconfirmed**: it signs the new user in (as Firebase does) but
///    the returned `AuthUser.isEmailVerified` is `false`, and any later `signIn` with a correct
///    password fails with `.emailNotVerified` until `confirmEmail` is called.
/// 4. `signOut` drains every `SessionScopedStore` **before** flipping the state to `.signedOut`, so
///    a screen reacting to the state change already sees empty stores.
/// 5. With no session, `refreshToken()` throws `.notSignedIn` — not `.sessionExpired` (that case
///    does not exist), and not a crash. `reloadUser`/`deleteAccount`/`updatePassword`/
///    `sendEmailVerification` answer `.failure(.notSignedIn)` for the same reason.
/// 6. `observeState()` emits the current value first, then every transition, and a subscriber that
///    arrives late still receives the final state (`bufferingNewest(1)`, i.e. StateFlow's
///    conflating behaviour).
///
/// Everything needed to steer a scenario is a constructor argument: `accounts`,
/// `federatedAccount`, `token` and `signInDelay` (use the last one to render a "signing in…"
/// spinner).
///
/// ```swift
/// // A preview of the signed-in screen, with no backend and no keychain:
/// let repo = InMemoryAuthRepository(accounts: [.init(email: "demo@plaud.ai", password: "demo")])
/// Task { _ = await repo.signIn(email: "demo@plaud.ai", password: "demo") }
/// ```
/// `@unchecked Sendable`: every mutable property (`accounts`, `sessionAccount`, `state`,
/// `continuations`) is documented above as guarded by `lock` and is in fact only touched through
/// `withLock`/an explicit `lock` pair; the rest (`lock`, `signInDelay`, `token`,
/// `federatedAccount`, `sessionStores`) is `let`. This fake is handed to SwiftUI previews and view
/// models, which is exactly the "one instance, several isolation domains" case.
public final class InMemoryAuthRepository: AuthRepository, AuthTokenProvider, @unchecked Sendable {
    /// One account this fake knows about.
    ///
    /// `password` is compared verbatim; pass `""` for federated (`provider != .password`) accounts,
    /// which then cannot be signed into with a password at all. `isEmailConfirmed` is the flag
    /// `signUp` clears and `confirmEmail` sets — this is what `.emailNotVerified` reports.
    public struct Account: Equatable, Sendable {
        public let email: String
        public let password: String
        /// Defaults to `email` (Android declares `uid: String = email`; Swift has no parameter that
        /// defaults to another parameter, hence the optional).
        public let uid: String
        public let displayName: String?
        public let isEmailConfirmed: Bool
        /// Which provider this account signs in through — also what `availableProviders()` reports.
        public let provider: AuthProvider

        public init(
            email: String,
            password: String = "",
            uid: String? = nil,
            displayName: String? = nil,
            isEmailConfirmed: Bool = true,
            provider: AuthProvider = .password
        ) {
            self.email = email
            self.password = password
            self.uid = uid ?? email
            self.displayName = displayName
            self.isEmailConfirmed = isEmailConfirmed
            self.provider = provider
        }
    }

    private let lock = NSLock()
    private let signInDelay: Duration
    private let token: String
    private let federatedAccount: Account?
    private let sessionStores: [any SessionScopedStore]

    /// Guarded by `lock`.
    private var accounts: [String: Account]
    /// The account behind the current session; `nil` while signed out. Guarded by `lock`.
    private var sessionAccount: Account?
    /// Guarded by `lock`.
    private var state: AuthState
    /// Guarded by `lock`.
    private var continuations: [UUID: AsyncStream<AuthState>.Continuation] = [:]

    public init(
        accounts: [Account] = [],
        federatedAccount: Account? = nil,
        sessionStores: [any SessionScopedStore] = [],
        token: String = "in-memory-token",
        signInDelay: Duration = .zero,
        initialUser: AuthUser? = nil
    ) {
        self.accounts = Dictionary(
            accounts.map { (Self.normalize($0.email), $0) },
            uniquingKeysWith: { _, last in last }
        )
        self.federatedAccount = federatedAccount
        self.sessionStores = sessionStores
        self.token = token
        self.signInDelay = signInDelay

        if let initialUser {
            // No account was supplied for a bare `AuthUser`, so synthesise the session's account
            // from it: sign-out / rotate-password / token access all key off `sessionAccount`.
            let synthetic = Account(
                email: initialUser.email ?? initialUser.uid,
                uid: initialUser.uid,
                displayName: initialUser.displayName,
                provider: initialUser.providers.first ?? .password
            )
            self.sessionAccount = synthetic
            self.state = .signedIn(initialUser)
        } else {
            self.sessionAccount = nil
            self.state = .unknown
        }
    }

    // MARK: - AuthRepository

    public var currentState: AuthState {
        withLock { state }
    }

    public func observeState() -> AsyncStream<AuthState> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.lock()
            // Yield the current value while still holding the lock: otherwise a transition could
            // slip in between "read the current value" and "subscribe" and be lost forever.
            continuation.yield(state)
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.removeContinuation(id)
            }
        }
    }

    public func signIn(email: String, password: String) async -> AppResult<AuthUser> {
        await waitForSignInDelay()
        return withLock {
            guard let account = accounts[Self.normalize(email)] else {
                return .failure(AuthError(kind: .invalidCredentials))
            }
            // Wrong password and "no such account" answer identically on purpose: distinguishing
            // them leaks which emails are registered.
            guard account.password == password else {
                return .failure(AuthError(kind: .invalidCredentials))
            }
            guard account.isEmailConfirmed else {
                return .failure(AuthError(kind: .emailNotVerified))
            }
            return completeSignIn(account)
        }
    }

    public func signUp(email: String, password: String) async -> AppResult<AuthUser> {
        await waitForSignInDelay()
        return withLock {
            let key = Self.normalize(email)
            guard accounts[key] == nil else {
                return .failure(AuthError(kind: .emailAlreadyInUse, email: email))
            }
            // The new account is *unconfirmed* — that is the whole point of this branch. The user is
            // signed in immediately (Firebase does the same), but `isEmailVerified` is false and a
            // later sign-in is refused until `confirmEmail`.
            let account = Account(
                email: email,
                password: password,
                uid: "in-memory-\(key)",
                isEmailConfirmed: false
            )
            return completeSignIn(account)
        }
    }

    public func sendPasswordResetEmail(_ email: String) async -> AppResult<Void> {
        // Always succeeds, even for an unknown address: a backend must not reveal which emails are
        // registered, so "no such account" cannot be an error the UI could branch on.
        .success(())
    }

    public func sendEmailVerification() async -> AppResult<Void> {
        withLock {
            if sessionAccount == nil {
                return AppResult<Void>.failure(AuthError(kind: .notSignedIn))
            }
            return AppResult<Void>.success(())
        }
    }

    public func updatePassword(_ newPassword: String) async -> AppResult<Void> {
        withLock {
            guard let account = sessionAccount else {
                return .failure(AuthError(kind: .notSignedIn))
            }
            let updated = account.withPassword(newPassword)
            store(updated)
            // Keep the session's account in step, or the next `reauthenticateWithPassword` compares
            // against the password the user just replaced.
            sessionAccount = updated
            return .success(())
        }
    }

    public func signInWithApple() async -> AppResult<AuthUser> {
        await signIn(provider: .apple)
    }

    public func signInWithGoogle() async -> AppResult<AuthUser> {
        await signIn(provider: .google)
    }

    /// Drains `sessionStores` **before** flipping the state — the order `SessionScopedStore`'s doc
    /// requires, and the reason a `.signedOut` observer can trust what it reads.
    public func signOut() async -> AppResult<Void> {
        await clearSessionStores()
        withLock {
            sessionAccount = nil
            transition(to: .signedOut(reason: .userInitiated))
        }
        return .success(())
    }

    public func deleteAccount() async -> AppResult<Void> {
        guard let current = withLock({ sessionAccount }) else {
            return .failure(AuthError(kind: .notSignedIn))
        }
        await clearSessionStores()
        withLock {
            accounts[Self.normalize(current.email)] = nil
            sessionAccount = nil
            transition(to: .signedOut(reason: .accountDeleted))
        }
        return .success(())
    }

    public func reauthenticateWithPassword(_ password: String) async -> AppResult<Void> {
        withLock {
            guard let account = sessionAccount else {
                return .failure(AuthError(kind: .notSignedIn))
            }
            guard account.password == password else {
                return .failure(AuthError(kind: .invalidCredentials))
            }
            return .success(())
        }
    }

    public func reloadUser() async -> AppResult<AuthUser> {
        withLock {
            guard let session = sessionAccount else {
                return .failure(AuthError(kind: .notSignedIn))
            }
            let fresh = accounts[Self.normalize(session.email)] ?? session
            republish(fresh)
            return .success(fresh.authUser)
        }
    }

    public func availableProviders() async -> Set<AuthProvider> {
        var providers: Set<AuthProvider> = [.password]
        if let federatedAccount { providers.insert(federatedAccount.provider) }
        return providers
    }

    // MARK: - AuthTokenProvider

    public func currentToken() async throws -> String {
        guard withLock({ sessionAccount != nil }) else { throw AuthError(kind: .notSignedIn) }
        return token
    }

    /// With no session this throws `.notSignedIn`, never `.sessionExpired` — this fake has no
    /// expiry, and `AuthError.Kind` has no `sessionExpired` case to throw.
    public func refreshToken() async throws -> String {
        guard withLock({ sessionAccount != nil }) else { throw AuthError(kind: .notSignedIn) }
        return token
    }

    // MARK: - Fake-only affordances

    /// Flips `Account.isEmailConfirmed` — the fake's stand-in for the user clicking the verification
    /// link. A no-op for an unknown address. When the confirmed account owns the current session the
    /// state is re-emitted with `isEmailVerified == true`.
    public func confirmEmail(_ email: String) async {
        withLock {
            let key = Self.normalize(email)
            guard let account = accounts[key] else { return }
            let confirmed = account.confirming()
            store(confirmed)
            if let session = sessionAccount, Self.normalize(session.email) == key {
                republish(confirmed)
            }
        }
    }

    // MARK: - Internals (every one of these assumes `lock` is held)

    private func signIn(provider: AuthProvider) async -> AppResult<AuthUser> {
        await waitForSignInDelay()
        return withLock {
            guard let account = federatedAccount, account.provider == provider else {
                return .failure(AuthError(kind: .providerNotEnabled, provider: provider))
            }
            guard account.isEmailConfirmed else {
                return .failure(AuthError(kind: .emailNotVerified))
            }
            return completeSignIn(account)
        }
    }

    private func completeSignIn(_ account: Account) -> AppResult<AuthUser> {
        store(account)
        sessionAccount = account
        let user = account.authUser
        transition(to: .signedIn(user))
        return .success(user)
    }

    private func republish(_ account: Account) {
        sessionAccount = account
        transition(to: .signedIn(account.authUser))
    }

    private func store(_ account: Account) {
        accounts[Self.normalize(account.email)] = account
    }

    private func removeContinuation(_ id: UUID) {
        withLock { continuations[id] = nil }
    }

    /// Publishes a state change to every live `observeState()` subscriber. `yield` is synchronous
    /// and never re-enters this object, so it is safe to call under the lock.
    private func transition(to newState: AuthState) {
        state = newState
        for continuation in continuations.values {
            continuation.yield(newState)
        }
    }

    private func clearSessionStores() async {
        for store in sessionStores {
            await store.clearForSignOut()
        }
    }

    private func waitForSignInDelay() async {
        guard signInDelay > .zero else { return }
        try? await Task.sleep(for: signInDelay)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

// MARK: - Account ↔ AuthUser

private extension InMemoryAuthRepository.Account {
    /// A phone-only account has no email to verify; its SMS code was the proof instead (no phone
    /// flow exists here, so this only matters for a federated `.phone` account supplied by a host).
    var authUser: AuthUser {
        AuthUser(
            uid: uid,
            email: email,
            displayName: displayName,
            isEmailVerified: isEmailConfirmed && provider != .phone,
            providers: [provider]
        )
    }

    func withPassword(_ newPassword: String) -> Self {
        InMemoryAuthRepository.Account(
            email: email,
            password: newPassword,
            uid: uid,
            displayName: displayName,
            isEmailConfirmed: isEmailConfirmed,
            provider: provider
        )
    }

    func confirming() -> Self {
        InMemoryAuthRepository.Account(
            email: email,
            password: password,
            uid: uid,
            displayName: displayName,
            isEmailConfirmed: true,
            provider: provider
        )
    }
}
