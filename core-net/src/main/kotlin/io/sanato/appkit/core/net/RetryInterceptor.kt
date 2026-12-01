package io.sanato.appkit.core.net

import okhttp3.Interceptor
import okhttp3.Request
import okhttp3.Response
import kotlin.math.min
import kotlin.math.pow

/**
 * 5xx 指数退避,429 读 `Retry-After`,非幂等请求(POST/PATCH)不重试——重试一个
 * 已经"部分执行"的 POST 有制造重复副作用的风险,不能一律重试。
 */
class RetryInterceptor(
    private val maxRetries: Int = 3,
    private val baseDelayMillis: Long = 500,
    private val maxDelayMillis: Long = 8_000,
) : Interceptor {
    override fun intercept(chain: Interceptor.Chain): Response {
        val request = chain.request()
        var response = chain.proceed(request)
        var attempt = 0

        while (attempt < maxRetries && isRetryable(request, response)) {
            val delayMillis = retryAfterMillis(response) ?: exponentialBackoffMillis(attempt)
            response.close()
            Thread.sleep(delayMillis)
            attempt++
            response = chain.proceed(request)
        }
        return response
    }

    private fun isRetryable(
        request: Request,
        response: Response,
    ): Boolean {
        if (!isIdempotent(request)) return false
        return response.code in 500..599 || response.code == 429
    }

    private fun isIdempotent(request: Request): Boolean = request.method in IDEMPOTENT_METHODS

    /**
     * `Retry-After` in milliseconds, clamped into `[0, maxDelayMillis]`.
     *
     * Two things the previous `header(...)?.toLongOrNull()?.times(1000)` got wrong:
     * an honest `Retry-After: 3600` used to block a non-cancellable dispatcher
     * thread for an hour per attempt (`maxDelayMillis` only ever clamped the
     * exponential branch), and a hostile/absurd value like `9999999999999999`
     * overflowed `* 1000` into a *negative* `Long`, which `Thread.sleep` rejects
     * with an `IllegalArgumentException` — not an `IOException`, so it escaped
     * `chain.proceed()` as an unchecked exception past every caller that only
     * handles `IOException`.
     *
     * The clamp compares seconds against `maxDelayMillis / 1000` *before*
     * multiplying, so neither the comparison nor the multiplication can overflow.
     * `Retry-After` still wins over local backoff when present — this is a
     * numeric-safety fix, not a policy change.
     */
    private fun retryAfterMillis(response: Response): Long? {
        if (response.code != 429) return null
        val seconds = response.header("Retry-After")?.trim()?.toLongOrNull() ?: return null
        // Negative delays make no sense and would also hit Thread.sleep's
        // IllegalArgumentException, so they collapse to an immediate retry.
        if (seconds <= 0L) return 0L
        // Integer division: any seconds value above this bound is already past the
        // cap, so clamp without ever forming `seconds * 1000`.
        if (seconds > maxDelayMillis / 1000L) return maxDelayMillis
        return seconds * 1000L
    }

    private fun exponentialBackoffMillis(attempt: Int): Long =
        min(baseDelayMillis * 2.0.pow(attempt).toLong(), maxDelayMillis)

    private companion object {
        val IDEMPOTENT_METHODS = setOf("GET", "HEAD", "OPTIONS", "PUT", "DELETE")
    }
}
