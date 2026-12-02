package io.sanato.appkit.auth.net.hilt

import io.sanato.appkit.core.auth.AuthTokenProvider
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The regression pin for "one expired token, ten refreshes".
 *
 * `AuthTokenAuthenticator` used to do `invalidateToken()` + `currentIdToken(forceRefresh = true)`
 * per `authenticate()` call, and `AuthInterceptor` sends a request **bare** whenever the cache is
 * empty — which `invalidateToken()` had just made it. That pair is a positive feedback loop: every
 * request issued during the refresh round trip finds no token, 401s, and forces *another* refresh.
 * It is not merely wasteful: with rotating refresh tokens N parallel refreshes can invalidate each
 * other and sign the user out, which is why iOS already has a single-flight refresh
 * (`SingleFlightTokenRefresh` in `AppKitAuthNetBridge`) and Android is aligned to the same
 * semantics here.
 */
class SingleFlightRefreshTest {
    private lateinit var server: MockWebServer

    /** Forces a refresh, slowly, and lets the test observe how many refreshes were started. */
    private class SlowRefreshingTokenProvider(
        private val refreshDelayMillis: Long,
    ) : AuthTokenProvider {
        private val lock = Any()

        /** Guarded by [lock]; read through [cached] so the interceptor sees the same value. */
        private var token: String? = "stale"

        val refreshCount = AtomicInteger(0)

        override suspend fun currentIdToken(forceRefresh: Boolean): String? {
            if (!forceRefresh) return cachedIdToken()
            refreshCount.incrementAndGet()
            Thread.sleep(refreshDelayMillis)
            return "fresh".also { synchronized(lock) { token = it } }
        }

        override fun cachedIdToken(): String? = synchronized(lock) { token }

        override suspend fun invalidateToken() {
            synchronized(lock) { token = null }
        }
    }

    @Before
    fun setUp() {
        server = MockWebServer()
        // Answers 200 only once the request carries the refreshed token, so the assertions can tell
        // "healed" from "never healed" — and so the server itself never becomes the bottleneck.
        server.dispatcher =
            object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse =
                    if (request.headers["Authorization"] == "Bearer fresh") {
                        MockResponse(code = 200)
                    } else {
                        MockResponse(code = 401)
                    }
            }
        server.start()
    }

    @After
    fun tearDown() {
        runCatching { server.close() }
    }

    @Test
    fun `ten concurrent 401s produce exactly one refresh`() {
        val tokenProvider = SlowRefreshingTokenProvider(refreshDelayMillis = 150)
        val client =
            OkHttpClient
                .Builder()
                .addInterceptor(AuthInterceptor(tokenProvider))
                .authenticator(AuthTokenAuthenticator(tokenProvider))
                .build()

        val codes = ConcurrentLinkedQueue<Int>()
        val failures = ConcurrentLinkedQueue<Throwable>()
        // Every thread waits for the others so all ten stale requests are genuinely in flight
        // together — otherwise the test would only prove that a *serial* 401 heals.
        val barrier = CyclicBarrier(CONCURRENCY)
        val threads =
            (1..CONCURRENCY).map {
                Thread {
                    try {
                        barrier.await(5, TimeUnit.SECONDS)
                        client.newCall(Request.Builder().url(server.url("/")).build()).execute().use {
                            codes += it.code
                        }
                    } catch (t: Throwable) {
                        failures += t
                    }
                }.apply { start() }
            }
        threads.forEach { it.join(15_000) }

        assertEquals("no call may throw: ${failures.toList()}", emptyList<Throwable>(), failures.toList())
        assertTrue("every request must be healed, got $codes", codes.all { it == 200 })
        // One 401 wave, one refresh. Ten would mean the refresh window itself re-arms the trigger.
        assertEquals(1, tokenProvider.refreshCount.get())
    }

    private companion object {
        const val CONCURRENCY = 10
    }
}

/**
 * The second half of the single-flight contract, and the reason the positive feedback loop closes:
 * a request that arrives while a refresh is running must **wait** for it instead of going out bare.
 *
 * `AuthInterceptor` sends a bare request when `cachedIdToken()` is null, and `invalidateToken()` —
 * the first thing a refresh does — is exactly what nulls it. So without this wait, every request
 * issued inside the refresh's round trip is guaranteed to 401 and re-arm the handler that caused
 * the refresh.
 */
class AuthInterceptorWaitsForInFlightRefreshTest {
    private lateinit var server: MockWebServer

    /** Holds the forced refresh open until the test releases it, so "in flight" is deterministic. */
    private class LatchedTokenProvider : AuthTokenProvider {
        private val lock = Any()
        private var token: String? = null

        val refreshStarted = CountDownLatch(1)
        val releaseRefresh = CountDownLatch(1)
        val refreshCount = AtomicInteger(0)

        override suspend fun currentIdToken(forceRefresh: Boolean): String? {
            if (!forceRefresh) return cachedIdToken()
            refreshCount.incrementAndGet()
            refreshStarted.countDown()
            releaseRefresh.await(5, TimeUnit.SECONDS)
            synchronized(lock) { token = "fresh" }
            return "fresh"
        }

        override fun cachedIdToken(): String? = synchronized(lock) { token }

        override suspend fun invalidateToken() {
            synchronized(lock) { token = null }
        }
    }

    @Before
    fun setUp() {
        server = MockWebServer()
        server.dispatcher =
            object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse =
                    if (request.headers["Authorization"] == "Bearer fresh") {
                        MockResponse(code = 200)
                    } else {
                        MockResponse(code = 401)
                    }
            }
        server.start()
    }

    @After
    fun tearDown() {
        runCatching { server.close() }
    }

    @Test
    fun `a request issued mid-refresh carries the refreshed token instead of going out bare`() {
        val tokenProvider = LatchedTokenProvider()
        val refresher = TokenRefresher(tokenProvider)
        val client =
            OkHttpClient
                .Builder()
                .addInterceptor(AuthInterceptor(tokenProvider, refresher = refresher))
                .build()

        val refreshThread = Thread { runBlocking { refresher.refresh() } }
        refreshThread.start()
        assertTrue("the refresh must have started", tokenProvider.refreshStarted.await(5, TimeUnit.SECONDS))

        val requestThread =
            Thread {
                client.newCall(Request.Builder().url(server.url("/")).build()).execute().use { }
            }
        requestThread.start()
        // Give the request every chance to reach the interceptor while the refresh is still held
        // open: a version that does not wait sends its (bare) request during this window.
        Thread.sleep(300)
        tokenProvider.releaseRefresh.countDown()

        requestThread.join(10_000)
        refreshThread.join(10_000)

        assertEquals(1, tokenProvider.refreshCount.get())
        assertEquals("Bearer fresh", server.takeRequest().headers["Authorization"])
    }
}
