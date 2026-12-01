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
///
/// The one intentional difference from Android: Android's authenticator returns `null` on a
/// refresh failure and lets the `401` propagate. Here a refresh failure is thrown as an
/// `AuthError` instead, because on iOS there is no "the server's 401 is more informative than
/// the refresh failure" argument — a dead refresh token is the actionable fact, and swallowing
/// it turns "your session expired" into a generic `HTTP 401`.
public final class AuthRequestAuthorizer: HTTPRequestInterceptor {
    private let tokens: any AuthTokenProvider
    private let singleFlight: SingleFlightTokenRefresh

    public init(tokenProvider: any AuthTokenProvider) {
        self.tokens = tokenProvider
        self.singleFlight = SingleFlightTokenRefresh(tokenProvider: tokenProvider)
    }

    // MARK: - HTTPRequestInterceptor

    public func decorate(_ request: HttpRequest) async throws -> HttpRequest {
        // The caller's own header wins — same rule as Android's `AuthInterceptor`.
        guard request.headerValue(AuthHeader.name) == nil else { return request }

        do {
            let token = try await tokens.currentToken()
            var decorated = request
            decorated.headers[AuthHeader.name] = AuthHeader.value(forToken: token)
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

        let stale = AuthHeader.token(fromValue: request.headerValue(AuthHeader.name))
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

        var retried = request
        retried.headers[AuthHeader.name] = AuthHeader.value(forToken: fresh)
        return retried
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
