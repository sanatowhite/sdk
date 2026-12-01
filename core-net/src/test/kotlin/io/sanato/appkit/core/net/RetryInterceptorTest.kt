package io.sanato.appkit.core.net

import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.Headers.Companion.headersOf
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class RetryInterceptorTest {
    private lateinit var server: MockWebServer
    private lateinit var client: OkHttpClient

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        client =
            OkHttpClient
                .Builder()
                .addInterceptor(RetryInterceptor(maxRetries = 3, baseDelayMillis = 1, maxDelayMillis = 5))
                .build()
    }

    @After
    fun tearDown() {
        server.close()
    }

    @Test
    fun `retries on 503 and eventually succeeds`() {
        server.enqueue(MockResponse(code = 503))
        server.enqueue(MockResponse(code = 503))
        server.enqueue(MockResponse(code = 200, body = "ok"))

        val response = client.newCall(Request.Builder().url(server.url("/")).build()).execute()

        assertEquals(200, response.code)
        assertEquals(3, server.requestCount)
    }

    @Test
    fun `does not retry POST even on 503`() {
        server.enqueue(MockResponse(code = 503))

        val body = "payload".toRequestBody("text/plain".toMediaType())
        val response =
            client
                .newCall(
                    Request
                        .Builder()
                        .url(server.url("/"))
                        .post(body)
                        .build(),
                ).execute()

        assertEquals(503, response.code)
        assertEquals(1, server.requestCount)
    }

    @Test
    fun `honors Retry-After header on 429`() {
        server.enqueue(MockResponse(code = 429, headers = headersOf("Retry-After", "0")))
        server.enqueue(MockResponse(code = 200, body = "ok"))

        val response = client.newCall(Request.Builder().url(server.url("/")).build()).execute()

        assertEquals(200, response.code)
        assertEquals(2, server.requestCount)
    }

    private fun clientWithDelayCap(maxDelayMillis: Long) =
        OkHttpClient
            .Builder()
            .addInterceptor(RetryInterceptor(maxRetries = 3, baseDelayMillis = 1, maxDelayMillis = maxDelayMillis))
            .build()

    /**
     * Regression: `Retry-After` used to bypass `maxDelayMillis` entirely, so an
     * honest `Retry-After: 3600` blocked the (non-cancellable) dispatcher thread
     * for an hour per attempt. Also asserts a non-zero wait, i.e. the header is
     * still honoured — just clamped — rather than silently dropped.
     */
    @Test
    fun `an hour-long Retry-After is capped at maxDelayMillis`() {
        server.enqueue(MockResponse(code = 429, headers = headersOf("Retry-After", "3600")))
        server.enqueue(MockResponse(code = 200, body = "ok"))
        val cappedClient = clientWithDelayCap(maxDelayMillis = 200)

        val startedAt = System.nanoTime()
        val response = cappedClient.newCall(Request.Builder().url(server.url("/")).build()).execute()
        val elapsedMillis = (System.nanoTime() - startedAt) / 1_000_000

        assertEquals(200, response.code)
        assertEquals(2, server.requestCount)
        assertTrue("the cap must still wait, got ${elapsedMillis}ms", elapsedMillis >= 150)
        assertTrue("the cap must not wait an hour, got ${elapsedMillis}ms", elapsedMillis < 5_000)
    }

    /**
     * Regression: `Retry-After: 9999999999999999` used to overflow `seconds * 1000`
     * into a negative Long; `Thread.sleep(negative)` throws IllegalArgumentException,
     * which is not an IOException and so propagated out of `chain.proceed()` as an
     * unchecked exception.
     */
    @Test
    fun `an overflowing Retry-After is clamped instead of throwing`() {
        server.enqueue(MockResponse(code = 429, headers = headersOf("Retry-After", "9999999999999999")))
        server.enqueue(MockResponse(code = 200, body = "ok"))
        val cappedClient = clientWithDelayCap(maxDelayMillis = 200)

        val startedAt = System.nanoTime()
        val response = cappedClient.newCall(Request.Builder().url(server.url("/")).build()).execute()
        val elapsedMillis = (System.nanoTime() - startedAt) / 1_000_000

        assertEquals(200, response.code)
        assertEquals(2, server.requestCount)
        assertTrue("the cap must not wait absurdly long, got ${elapsedMillis}ms", elapsedMillis < 5_000)
    }

    /** The 5xx path never read `Retry-After` and still must not — it stays on local backoff. */
    @Test
    fun `a 503 carrying Retry-After still uses the local exponential backoff`() {
        server.enqueue(MockResponse(code = 503, headers = headersOf("Retry-After", "3600")))
        server.enqueue(MockResponse(code = 200, body = "ok"))

        val startedAt = System.nanoTime()
        val response = client.newCall(Request.Builder().url(server.url("/")).build()).execute()
        val elapsedMillis = (System.nanoTime() - startedAt) / 1_000_000

        assertEquals(200, response.code)
        assertEquals(2, server.requestCount)
        assertTrue("a 503 must not honour Retry-After, got ${elapsedMillis}ms", elapsedMillis < 2_000)
    }

    @Test
    fun `gives up after maxRetries and returns last failing response`() {
        repeat(4) { server.enqueue(MockResponse(code = 503)) }

        val response = client.newCall(Request.Builder().url(server.url("/")).build()).execute()

        assertEquals(503, response.code)
        assertEquals(4, server.requestCount)
    }
}
