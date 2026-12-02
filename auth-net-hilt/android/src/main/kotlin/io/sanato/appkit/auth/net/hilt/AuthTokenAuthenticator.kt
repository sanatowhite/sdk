package io.sanato.appkit.auth.net.hilt

import io.sanato.appkit.core.auth.AuthTokenProvider
import kotlinx.coroutines.runBlocking
import okhttp3.Authenticator
import okhttp3.Request
import okhttp3.Response
import okhttp3.Route

/**
 * Self-heals a 401 by forcing a fresh token and retrying exactly once.
 *
 * The one deliberate `runBlocking` in this module: OkHttp's
 * [Authenticator.authenticate] contract is documented as allowed to block
 * (it's the designated synchronous extension point for "go get a new
 * credential"), and it never runs on the caller's original thread — unlike
 * [AuthInterceptor], which runs on every request and must stay non-blocking.
 *
 * The blocking call goes through [refresher] rather than straight to
 * [AuthTokenProvider.currentIdToken]: ten threads that hit 401 together must produce **one**
 * refresh, not ten. Refreshing per call is what turned a single expired token into a refresh storm
 * (and, with rotating refresh tokens, into a signed-out user) — see [TokenRefresher]'s KDoc.
 *
 * @param allowedHosts hosts this authenticator is willing to heal a 401 for. `null` (the default)
 *   preserves the historical behaviour — heal whatever host answered — which is also the unsafe
 *   choice: the credential being replayed belongs to the app's user, and a `401` from any other
 *   host (an analytics endpoint, a URL that came out of a redirect) would be answered with a fresh
 *   login token. Pass the API host explicitly when it is known.
 *
 * Defaulted parameters plus `@JvmOverloads` so the published
 * `AuthTokenAuthenticator(AuthTokenProvider)` constructor survives — see [AuthInterceptor]'s KDoc.
 */
class AuthTokenAuthenticator
    @JvmOverloads
    constructor(
        tokenProvider: AuthTokenProvider,
        private val allowedHosts: Set<String>? = null,
        private val refresher: TokenRefresher = TokenRefresher(tokenProvider),
    ) : Authenticator {
        override fun authenticate(
            route: Route?,
            response: Response,
        ): Request? {
            // A prior response on this chain means we already retried once — give up rather
            // than loop forever against a backend that keeps rejecting every token we send.
            if (response.priorResponse != null) return null

            if (!allowedHosts.allowsHost(response.request.url.host)) return null

            val stale = response.request.header(AuthInterceptor.HEADER)?.removePrefix(AuthInterceptor.PREFIX)
            val fresh =
                runBlocking {
                    refresher.refresh()
                } ?: return null // No credential available (signed out) — let the 401 propagate.

            if (fresh == stale) return null // Same token came back — retrying would just 401 again.

            return response.request
                .newBuilder()
                .header(AuthInterceptor.HEADER, "${AuthInterceptor.PREFIX}$fresh")
                .build()
        }
    }
