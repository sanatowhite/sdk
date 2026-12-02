package io.sanato.appkit.auth.net.hilt

import io.sanato.appkit.core.auth.AuthTokenProvider
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test

class AuthInterceptorTest {
    private lateinit var server: MockWebServer

    private class FakeTokenProvider(
        var cached: String? = null,
    ) : AuthTokenProvider {
        override suspend fun currentIdToken(forceRefresh: Boolean): String? = cached

        override fun cachedIdToken(): String? = cached

        override suspend fun invalidateToken() {
            cached = null
        }
    }

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        runCatching { server.close() }
    }

    @Test
    fun `attaches a Bearer header when a cached token is available`() {
        val tokenProvider = FakeTokenProvider(cached = "abc123")
        val client = OkHttpClient.Builder().addInterceptor(AuthInterceptor(tokenProvider)).build()
        server.enqueue(MockResponse(code = 200))

        client.newCall(Request.Builder().url(server.url("/")).build()).execute().close()

        assertEquals("Bearer abc123", server.takeRequest().headers["Authorization"])
    }

    @Test
    fun `sends the request bare when there is no cached token`() {
        val tokenProvider = FakeTokenProvider(cached = null)
        val client = OkHttpClient.Builder().addInterceptor(AuthInterceptor(tokenProvider)).build()
        server.enqueue(MockResponse(code = 200))

        client.newCall(Request.Builder().url(server.url("/")).build()).execute().close()

        assertNull(server.takeRequest().headers["Authorization"])
    }

    @Test
    fun `does not overwrite a manually-set Authorization header`() {
        val tokenProvider = FakeTokenProvider(cached = "abc123")
        val client = OkHttpClient.Builder().addInterceptor(AuthInterceptor(tokenProvider)).build()
        server.enqueue(MockResponse(code = 200))

        client
            .newCall(
                Request
                    .Builder()
                    .url(server.url("/"))
                    .header("Authorization", "Bearer manual-token")
                    .build(),
            ).execute()
            .close()

        assertEquals("Bearer manual-token", server.takeRequest().headers["Authorization"])
    }

    // ── Host allow-list ──────────────────────────────────────────────

    @Test
    fun `attaches a token to a host on the allow-list`() {
        val tokenProvider = FakeTokenProvider(cached = "abc123")
        val client =
            OkHttpClient
                .Builder()
                .addInterceptor(AuthInterceptor(tokenProvider, allowedHosts = setOf(server.hostName.uppercase())))
                .build()
        server.enqueue(MockResponse(code = 200))

        client.newCall(Request.Builder().url(server.url("/")).build()).execute().close()

        // Upper-case on purpose: `HttpUrl.host` is lower-cased, a hand-written allow-list need not
        // be, and "the host is in the list but spelled differently" must not silently stop auth.
        assertEquals("Bearer abc123", server.takeRequest().headers["Authorization"])
    }

    @Test
    fun `does not attach a token to a host that is not on the allow-list`() {
        val tokenProvider = FakeTokenProvider(cached = "abc123")
        val client =
            OkHttpClient
                .Builder()
                .addInterceptor(AuthInterceptor(tokenProvider, allowedHosts = setOf("api.example.com")))
                .build()
        server.enqueue(MockResponse(code = 200))

        client.newCall(Request.Builder().url(server.url("/")).build()).execute().close()

        // Nothing else stops this: the interceptor used to hand the user's bearer token to any host
        // a request happened to point at (a redirect target, a URL out of remote config).
        assertNull(server.takeRequest().headers["Authorization"])
    }

    @Test
    fun `a null allow-list keeps the historical behaviour of attaching to any host`() {
        val tokenProvider = FakeTokenProvider(cached = "abc123")
        val client = OkHttpClient.Builder().addInterceptor(AuthInterceptor(tokenProvider, allowedHosts = null)).build()
        server.enqueue(MockResponse(code = 200))

        client.newCall(Request.Builder().url(server.url("/")).build()).execute().close()

        // The default must not change what an existing consumer's client does — it is a documented
        // footgun, not a behaviour change.
        assertEquals("Bearer abc123", server.takeRequest().headers["Authorization"])
    }
}
