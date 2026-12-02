import AppKitAuth
import AppKitNet
import Foundation

/// `AppKitAuth` → `AppKitNet`, WebSocket side.
///
/// `WebSocketTokenProvider` is owned by `AppKitNet` (`WebSocketFactory` needs a bearer token for
/// the handshake but must not know what auth is); this is the adapter that satisfies it from an
/// `AuthTokenProvider`. Same shape as Android's `AuthWebSocketTokenProvider` in `:auth-net-hilt`.
///
/// Lives in the same target as `AuthRequestAuthorizer` on purpose: both serve the same pair of
/// Tier-1 modules, and two targets for one pair would mean two `allowedDependencies` entries and
/// two README rows for one wiring fact (Android's README makes the same argument).
public final class AuthWebSocketTokenProvider: WebSocketTokenProvider {
    private let tokens: any AuthTokenProvider

    public init(tokenProvider: any AuthTokenProvider) {
        self.tokens = tokenProvider
    }

    /// A socket handshake asks once, at connect time.
    ///
    /// Deliberately `currentToken()` and not `refreshToken()`: the handshake is not the place to
    /// discover that the token is stale (there is no `401` to react to mid-upgrade), and forcing
    /// a refresh on every reconnect would turn a flaky network into a token-endpoint storm. If
    /// the token really is dead, the server rejects the upgrade and the reconnect policy in the
    /// host takes over.
    public func token() async throws -> String {
        try await tokens.currentToken()
    }
}
