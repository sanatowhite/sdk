package io.sanato.appkit.auth.net.hilt

import io.sanato.appkit.core.auth.AuthTokenProvider
import okhttp3.Interceptor
import okhttp3.Response

/**
 * Attaches the current auth token to every request, via the
 * `additionalInterceptors` parameter [io.sanato.appkit.core.net.HttpClientFactory.okHttpClient]
 * already exposes — `:core-net` needs zero changes for this to work.
 *
 * Deliberately non-blocking: [Interceptor.intercept] isn't `suspend`, and
 * calling `runBlocking` on every request would introduce a real per-request
 * cost just to shave the rare cold-start 401 (see [AuthTokenAuthenticator] for
 * where the one unavoidable blocking call in this module lives, and why it's
 * fine there but not here).
 *
 * One exception, and it is not a refresh: when the cache is empty *and* a refresh is already in
 * flight, this waits for that flight (bounded — see [TokenRefresher.awaitInFlightBlocking]) instead
 * of sending a bare request. Sending bare is what used to re-arm the 401 handler for every request
 * issued during the refresh round trip.
 *
 * ⚠️ **`allowedHosts` defaults to `null`, i.e. every host gets the token.** That is the historical
 * behaviour and it is a footgun: any request that ends up on this client — a redirect target, a URL
 * from remote config — is handed the signed-in user's `Authorization` header. Pass your API host.
 * OkHttp's own cross-host redirect strip is not a substitute: the authenticator can replay a
 * request to a host the interceptor never decorated.
 *
 * @param allowedHosts hosts this interceptor may attach a token to. `null` = all of them (see the
 *   warning above).
 * @param refresher the same instance [AuthTokenAuthenticator] refreshes through; two instances do
 *   not coalesce, they only lose the "wait instead of sending bare" behaviour.
 *
 * Both new parameters are defaulted **and** the constructor is `@JvmOverloads`: a defaulted
 * parameter alone would drop the published `AuthInterceptor(AuthTokenProvider)` JVM constructor and
 * quietly break binary compatibility for every consumer already compiled against it
 * (`apiCheck` catches exactly this).
 */
class AuthInterceptor
    @JvmOverloads
    constructor(
        private val tokenProvider: AuthTokenProvider,
        private val allowedHosts: Set<String>? = null,
        private val refresher: TokenRefresher = TokenRefresher(tokenProvider),
    ) : Interceptor {
        override fun intercept(chain: Interceptor.Chain): Response {
            val request = chain.request()
            if (!allowedHosts.allowsHost(request.url.host)) return chain.proceed(request)
            // Already has an Authorization header (caller set it manually) — don't overwrite it.
            if (request.header(HEADER) != null) return chain.proceed(request)

            val cached = tokenProvider.cachedIdToken()
            // Empty cache + a refresh already under way: wait for it (bounded) instead of sending a
            // bare request, which would 401 and re-arm the very handler that started the refresh.
            val token = cached ?: refresher.awaitInFlightBlocking() ?: return chain.proceed(request)
            return chain.proceed(request.newBuilder().header(HEADER, "$PREFIX$token").build())
        }

        companion object {
            const val HEADER: String = "Authorization"
            const val PREFIX: String = "Bearer "
        }
    }
