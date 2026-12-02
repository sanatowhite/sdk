import AppKitAuth
import AppKitNet
import Foundation

/// `AppKitAuth` → `AppKitNet`, HTTP side. The iOS counterpart of Android's `AuthInterceptor`
/// plus `AuthTokenAuthenticator` (both shipped by the `:auth-net-hilt` module).
///
/// **Why this is its own target and not code inside `AppKitNet`:** a network layer that knows
/// what an `AuthTokenProvider` is cannot be used by an app that never signs anyone in, and
/// `AppKitNet` would then depend on `AppKitAuth`. The tier rule forbids exactly that edge; the
/// bridge is the only place allowed to know both sides.
///
/// Behaviour, deliberately identical to the Android pair:
///
/// 1. **Attach** — the current token goes on as `Authorization: Bearer <token>` unless the
///    caller already set that header (a caller that set one means it, e.g. a service token).
/// 2. **Heal once** — a `401` triggers one forced refresh and one replay with the fresh token.
///    A second `401` is returned as the final answer: blindly replaying against a backend that
///    rejects every token we have is an infinite loop driven by the server.
/// 3. **Give up quietly** when the refresh hands back the *same* token — replaying it would
///    earn the same 401 one round trip later.
/// 4. **Only hosts you name** (when you name any) ever see the token, on both hooks — see
///    `allowedHosts` below.
/// 5. **The caller's own header wins on the retry too.** `decorate` leaves a caller-set
///    `Authorization` alone, so `authorizeRetry` must not rewrite it either: it only ever
///    replaces a value *this* authorizer minted. Before that check, a caller that authenticated
///    with its own service token had it silently swapped for the signed-in user's session token
///    on the second attempt.
///
/// The one intentional difference from Android: Android's authenticator returns `null` on a
/// refresh failure and lets the `401` propagate. Here a refresh failure is thrown as an
/// `AuthError` instead, because on iOS there is no "the server's 401 is more informative than
/// the refresh failure" argument — a dead refresh token is the actionable fact, and swallowing
/// it turns "your session expired" into a generic `HTTP 401`.
///
/// There is deliberately **no** "wait for the in-flight refresh" step here the way Android's
/// interceptor has one: `SingleFlightTokenRefresh` never empties the provider's token first (the
/// provider keeps its own cache and simply replaces it), so there is no window in which a
/// concurrent request finds no token as a *result* of a refresh.
public final class AuthRequestAuthorizer: HTTPRequestInterceptor {
    private let tokens: any AuthTokenProvider
    private let singleFlight: SingleFlightTokenRefresh
    private let allowedHosts: Set<String>?
    private let attached: AttachedTokenHistory

    /// - Parameters:
    ///   - tokenProvider: supplies the current token and forced refreshes.
    ///   - allowedHosts: the hosts that may receive `Authorization`. `nil` (the default) means
    ///     **every** host, which is the historical behaviour and is a footgun, not a safe
    ///     default: any request that lands on this client — a redirect target, a URL out of
    ///     remote config — is handed the signed-in user's bearer token. Pass your API host.
    public init(
        tokenProvider: any AuthTokenProvider,
        allowedHosts: Set<String>? = nil
    ) {
        self.tokens = tokenProvider
        self.singleFlight = SingleFlightTokenRefresh(tokenProvider: tokenProvider)
        self.allowedHosts = allowedHosts
        self.attached = AttachedTokenHistory()
    }

    // MARK: - HTTPRequestInterceptor

    public func decorate(_ request: HttpRequest) async throws -> HttpRequest {
        guard isAllowed(request.url) else { return request }

        // The caller's own header wins — same rule as Android's `AuthInterceptor`.
        guard request.headerValue(AuthHeader.name) == nil else { return request }

        do {
            let token = try await tokens.currentToken()
            var decorated = request
            let value = AuthHeader.value(forToken: token)
            decorated.headers[AuthHeader.name] = value
            attached.record(value)
            return decorated
        } catch is AuthError {
            // No credential available (signed out, or the store is empty): send the request
            // unauthenticated instead of failing it locally. A public endpoint still works,
            // and a protected one answers 401 — which is the honest answer, and the one the
            // caller can act on. Only `AuthError` is swallowed; a transport error from the
            // token store must not be hidden.
            return request
        }
    }

    public func authorizeRetry(
        for request: HttpRequest,
        response: HttpResponse
    ) async throws -> HttpRequest? {
        guard response.status == 401 else { return nil }
        guard isAllowed(request.url) else { return nil }

        // Rule 5: only a header this authorizer minted may be replaced. A caller-supplied
        // credential means the caller's own auth scheme was rejected, and answering that with the
        // user's session token would be both wrong and a credential mix-up.
        guard let sent = request.headerValue(AuthHeader.name), attached.contains(sent) else {
            return nil
        }

        let stale = AuthHeader.token(fromValue: sent)
        let fresh: String
        do {
            fresh = try await singleFlight.token()
        } catch let error as AuthError {
            throw error
        } catch {
            throw Self.authError(from: error)
        }

        // Same token came back: a replay would 401 again, so accept the 401 now.
        guard fresh != stale else { return nil }

        let value = AuthHeader.value(forToken: fresh)
        attached.record(value)
        var retried = request
        retried.headers[AuthHeader.name] = value
        return retried
    }

    /// `nil` allow-list means "no restriction", the pre-existing behaviour; otherwise the host
    /// must be listed, compared case-insensitively because `URL.host` is lower-cased while a
    /// hand-written list need not be. Host only — not port, not scheme — the same granularity
    /// OkHttp uses when it strips `Authorization` across a redirect.
    private func isAllowed(_ url: URL) -> Bool {
        guard let allowedHosts else { return true }
        guard let host = url.host else { return false }
        return allowedHosts.contains { $0.caseInsensitiveCompare(host) == .orderedSame }
    }

    /// Normalises a refresh failure into the domain error the caller can act on.
    ///
    /// `AuthTokenProvider.refreshToken()` already throws `AuthError` for the interesting
    /// cases; anything else is a store/transport failure underneath it. Mapping `URLError`
    /// to `.network` keeps the distinction the UI needs ("check your connection" vs "sign in
    /// again") instead of collapsing both into `.unknown`.
    private static func authError(from error: any Error) -> AuthError {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .timedOut,
                 .dataNotAllowed:
                return AuthError(kind: .network, underlying: error)
            default:
                return AuthError(kind: .unknown, code: "\(urlError.code.rawValue)", underlying: error)
            }
        }
        return AuthError(kind: .unknown, underlying: error)
    }
}

/// Remembers which `Authorization` values this authorizer put on the wire, so `authorizeRetry`
/// can tell its own header from one the caller supplied.
///
/// A bounded history rather than "compare with the provider's current token": by the time a `401`
/// comes back, a *different* request may already have refreshed the token, and the current value
/// would then not match the (still legitimate, still ours) value on this request. Comparing
/// against what we minted is the only test that stays true across concurrency.
///
/// Bounded because it is a memory structure fed by every authenticated request; 32 entries is far
/// more than the number of requests that can be in flight against one client at any moment.
///
/// Every method is synchronous so the `NSLock` never has to be taken from an `async` context
/// (`NSLock.lock()` is `noasync` in the Swift 6 language mode).
final class AttachedTokenHistory {
    private let lock = NSLock()
    private let limit: Int
    private var values: [String] = []

    init(limit: Int = 32) {
        self.limit = limit
    }

    func record(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        values.append(value)
        if values.count > limit {
            values.removeFirst(values.count - limit)
        }
    }

    func contains(_ value: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return values.contains(value)
    }
}

/// Coalesces concurrent refreshes into one.
///
/// Ten requests hitting `401` at the same moment must produce **one** refresh, not ten: token
/// endpoints are rate-limited, and a refresh storm is how "one expired token" escalates into
/// "every request fails, and the account gets throttled". It is not just an optimisation —
/// with rotating refresh tokens, N parallel refreshes can invalidate each other and leave the
/// user signed out.
///
/// An `actor` gives the mutual exclusion; sharing one `Task` gives error propagation for free
/// (every waiter observes the *first* caller's failure rather than issuing its own attempt).
/// The in-flight slot is cleared when the attempt finishes, so a *later* `401` (a genuinely
/// stale token minted after the refresh) still gets its own refresh.
///
/// Android's `TokenRefresher` is the same construction with `Mutex` + one shared
/// `CompletableDeferred`; the two are kept semantically identical on purpose (same coalescing,
/// same error fan-out, same "cleared when finished" slot).
actor SingleFlightTokenRefresh {
    private let tokenProvider: any AuthTokenProvider
    private var inFlight: Task<String, any Error>?

    init(tokenProvider: any AuthTokenProvider) {
        self.tokenProvider = tokenProvider
    }

    func token() async throws -> String {
        if let inFlight {
            return try await inFlight.value
        }
        let task = Task { [tokenProvider] in
            try await tokenProvider.refreshToken()
        }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }
}

extension HttpRequest {
    /// Case-insensitive header lookup — `HttpRequest.headers` is a plain dictionary, so
    /// "authorization" and "Authorization" are two different keys.
    func headerValue(_ name: String) -> String? {
        if let exact = headers[name] { return exact }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}
