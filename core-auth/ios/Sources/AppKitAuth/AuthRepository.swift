import AppKitCommon
import Foundation

/// Provider-agnostic identity/session contract.
///
/// Firebase is only one possible implementation; nothing in this protocol mentions it (that
/// is ADR 0011 condition 2 applied to auth). All results are `AppResult`, never thrown —
/// the convention `AppKitNet`'s `safeApiCall` established.
public protocol AuthRepository: AnyObject {
    /// Cold start's initial value must be `.unknown` — see `AuthState`.
    var currentState: AuthState { get }

    /// Mirrors Kotlin's `authState: StateFlow<AuthState>`: emits the current value
    /// immediately, then every transition.
    func observeState() -> AsyncStream<AuthState>

    // MARK: Email + password
    func signIn(email: String, password: String) async -> AppResult<AuthUser>
    func signUp(email: String, password: String) async -> AppResult<AuthUser>
    func sendPasswordResetEmail(_ email: String) async -> AppResult<Void>
    func sendEmailVerification() async -> AppResult<Void>
    /// May fail with `.requiresRecentLogin`.
    func updatePassword(_ newPassword: String) async -> AppResult<Void>

    // MARK: Federated
    func signInWithApple() async -> AppResult<AuthUser>
    func signInWithGoogle() async -> AppResult<AuthUser>

    // MARK: Session lifecycle
    func signOut() async -> AppResult<Void>
    func deleteAccount() async -> AppResult<Void>
    /// Keeps the current account fixed while re-verifying the password. Re-running
    /// `signIn(email:password:)` would risk silently switching to a different account if the
    /// email were mistyped.
    func reauthenticateWithPassword(_ password: String) async -> AppResult<Void>
    func reloadUser() async -> AppResult<AuthUser>

    /// Which methods can be offered right now (e.g. Apple is dropped below iOS 13 or when the
    /// host hasn't configured a Services ID).
    func availableProviders() async -> Set<AuthProvider>
}

/// Supplies the current access token to the network layer.
///
/// Lives in `AppKitAuth` so `AppKitNet` can define its own duck-typed
/// `WebSocketTokenProvider`/header injection without depending on this module. The bridge
/// adapts one to the other in the composition root (Android: `auth-net-hilt`).
/// `Sendable` because a provider is handed to the network layer's bridge, which reads it from
/// whichever thread a request happens to run on — and, in `AppKitAuthNetBridge`, from inside an
/// `actor` that coalesces refreshes. Declaring it here is what lets those callers hold the same
/// instance without an escape hatch.
public protocol AuthTokenProvider: AnyObject, Sendable {
    func currentToken() async throws -> String
    /// Forces a refresh. Throws `AuthError` — `.notSignedIn` when there is no session to refresh
    /// (there is no `sessionExpired` *kind*; `SignOutReason.sessionExpired` is a different type),
    /// and the classified error when the refresh fails at the transport.
    func refreshToken() async throws -> String
}

/// Per-user state that must be wiped on sign-out.
///
/// Mirrors Android `:core-auth`'s `SessionScopedStore`: anything holding the previous user's
/// data (an in-memory cache, an open socket) registers here, and `signOut` invokes every
/// registration **before** flipping the state to `.signedOut`.
public protocol SessionScopedStore: AnyObject {
    /// Must be idempotent and must never throw — a misbehaving store cannot be allowed to
    /// block sign-out.
    func clearForSignOut() async
}

/// Holds the registered `SessionScopedStore`s.
///
/// Android gets this from Dagger's `Set<SessionScopedStore>` multibinding; Swift has no
/// multibinding, so the collection is explicit. Sign-out implementations call
/// `clearAll()` — a repository that flips `AuthState` without draining this registry would
/// leak the previous session.
public final class SessionScopedRegistry {
    private let lock = NSLock()
    private var stores: [any SessionScopedStore] = []

    public init(_ stores: [any SessionScopedStore] = []) {
        self.stores = stores
    }

    public func register(_ store: any SessionScopedStore) {
        lock.lock()
        stores.append(store)
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return stores.count
    }

    public func clearAll() async {
        // Snapshot synchronously, then await outside the lock: holding `NSLock` across an `await`
        // is a deadlock waiting to happen (and the compiler flags it).
        for store in storeSnapshot() {
            await store.clearForSignOut()
        }
    }

    private func storeSnapshot() -> [any SessionScopedStore] {
        lock.lock()
        defer { lock.unlock() }
        return stores
    }
}

/// Convenience: a store built from a closure, so a host doesn't need to declare a type per
/// registration.
public final class ClosureSessionScopedStore: SessionScopedStore {
    private let handler: () async -> Void

    public init(_ handler: @escaping () async -> Void) {
        self.handler = handler
    }

    public func clearForSignOut() async {
        await handler()
    }
}
