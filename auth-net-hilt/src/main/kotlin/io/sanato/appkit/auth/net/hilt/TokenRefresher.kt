package io.sanato.appkit.auth.net.hilt

import io.sanato.appkit.core.auth.AuthTokenProvider
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.cancellation.CancellationException

/**
 * Coalesces concurrent token refreshes into one — the Android half of the single-flight refresh
 * iOS has always had (`SingleFlightTokenRefresh`, an actor holding one shared `Task`).
 *
 * **Why it must exist.** [AuthTokenAuthenticator] used to refresh per `authenticate()` call, and
 * [AuthInterceptor] sends a request *bare* whenever the cache is empty — which
 * `AuthTokenProvider.invalidateToken()` had just made it. So every request issued inside one
 * refresh's round trip came back `401` and forced *another* refresh: a positive feedback loop
 * whose cost is not just wasted requests. Token endpoints are rate-limited, and with rotating
 * refresh tokens N parallel refreshes can invalidate each other and sign the user out — the same
 * argument the iOS side documents.
 *
 * **What "single flight" means here.** Ten threads that hit `401` at the same moment produce
 * **one** `invalidateToken()` + one `currentIdToken(forceRefresh = true)`; the other nine await
 * the same [CompletableDeferred] and receive the first caller's result (or its failure) — exactly
 * what awaiting one shared `Task` does in the iOS actor. The slot is cleared when the attempt
 * finishes, so a *later* 401 (a genuinely stale token minted after that refresh) still gets its
 * own refresh instead of being handed a token from the previous attempt forever.
 *
 * `Mutex` + a shared [CompletableDeferred] is the literal counterpart of "actor + one `Task`
 * property": mutual exclusion guards the in-flight slot, the `CompletableDeferred` is the shared
 * result every waiter subscribes to. The only non-obvious bit is the [NonCancellable] cleanup —
 * releasing the slot is the one thing that must happen even when the refreshing coroutine is
 * itself cancelled, or every future refresh would join a dead deferred.
 *
 * Construct **one instance per token provider** and share it between [AuthInterceptor] and
 * [AuthTokenAuthenticator] (the Hilt module does this with a `@Singleton`). Two instances do not
 * *crash* anything — they simply stop coalescing, which is the defect this class exists to fix.
 */
class TokenRefresher(
    private val tokenProvider: AuthTokenProvider,
) {
    private val mutex = Mutex()
    private var inFlight: CompletableDeferred<String?>? = null

    /**
     * Forces a refresh, or joins the one already running.
     *
     * - `null` means "there is no token to hand out" (signed out, or the provider returned
     *   nothing) — the same answer [AuthTokenProvider.currentIdToken] gives.
     * - A failure is delivered to **every** waiter, not just the caller that started the attempt,
     *   so one dead refresh token produces one error instead of N independent retries.
     */
    suspend fun refresh(): String? {
        val (shared, isOwner) =
            mutex.withLock {
                val running = inFlight
                if (running != null) {
                    running to false
                } else {
                    CompletableDeferred<String?>().also { inFlight = it } to true
                }
            }

        if (isOwner) runRefresh(shared)
        return shared.await()
    }

    /**
     * The result of the refresh currently in flight, or `null` when none is running.
     *
     * Used by [AuthInterceptor], which must not *start* a refresh (that would be a storm driven by
     * request volume) but must not send a bare request while one is already under way either.
     */
    suspend fun awaitInFlight(): String? {
        val running = mutex.withLock { inFlight } ?: return null
        return running.await()
    }

    /**
     * Blocking form of [awaitInFlight], for the two OkHttp extension points that are not `suspend`
     * ([okhttp3.Interceptor.intercept] and [okhttp3.Authenticator.authenticate]).
     *
     * Bounded on purpose: an unbounded wait in an interceptor turns "the refresh stalled" into
     * "every request on this client hangs", and if a consumer's `AuthTokenProvider` refreshes
     * through this same client, waiting forever would deadlock its dispatcher. Timing out
     * degrades to the pre-fix behaviour (send without the header) rather than hanging.
     */
    fun awaitInFlightBlocking(timeoutMillis: Long = DEFAULT_IN_FLIGHT_WAIT_MILLIS): String? =
        runBlocking { withTimeoutOrNull(timeoutMillis) { awaitInFlight() } }

    private suspend fun runRefresh(shared: CompletableDeferred<String?>) {
        try {
            // Dropping the stale token first is the pre-existing contract (a failed refresh must
            // not leave the rejected token attachable). It now happens once per refresh rather
            // than once per 401 — and `AuthInterceptor` waits for this flight instead of reading
            // the hole it leaves.
            tokenProvider.invalidateToken()
            shared.complete(tokenProvider.currentIdToken(forceRefresh = true))
        } catch (e: CancellationException) {
            // The caller's coroutine went away (a cancelled OkHttp call, a torn-down scope).
            // Waiters live on *other* coroutines and must not be cancelled by it: they get "no
            // token" and each decides for itself (bare request, or let the 401 through). This
            // caller still rethrows, which is what structured concurrency requires.
            shared.complete(null)
            throw e
        } catch (t: Throwable) {
            shared.completeExceptionally(t)
        } finally {
            withContext(NonCancellable) {
                mutex.withLock { if (inFlight === shared) inFlight = null }
            }
        }
    }

    companion object {
        /**
         * How long [awaitInFlightBlocking] waits before giving up and letting the caller proceed
         * without a header. Longer than a typical token refresh round trip, shorter than the point
         * where a stalled refresh becomes an app-wide hang.
         */
        const val DEFAULT_IN_FLIGHT_WAIT_MILLIS: Long = 10_000
    }
}
