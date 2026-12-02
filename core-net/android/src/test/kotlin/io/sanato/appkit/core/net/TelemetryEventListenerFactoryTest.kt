package io.sanato.appkit.core.net

import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class TelemetryEventListenerFactoryTest {
    private lateinit var server: MockWebServer

    private class RecordingSink : NetworkMetricsSink {
        var lastRouteTemplate: String? = null
        var lastMethod: String? = null
        var lastStatus: Int? = null
        var lastFailed: Boolean? = null
        var reportCount = 0

        override fun onRequestCompleted(
            routeTemplate: String,
            method: String,
            httpStatus: Int?,
            totalMillis: Long,
            failed: Boolean,
        ) {
            reportCount++
            lastRouteTemplate = routeTemplate
            lastMethod = method
            lastStatus = httpStatus
            lastFailed = failed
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
    fun `reports method status and success on a completed call`() {
        val sink = RecordingSink()
        val client =
            OkHttpClient
                .Builder()
                .eventListenerFactory(TelemetryEventListenerFactory(sink))
                .build()
        server.enqueue(MockResponse(code = 200, body = "ok"))

        client.newCall(Request.Builder().url(server.url("/ping")).build()).execute().close()

        assertEquals(1, sink.reportCount)
        assertEquals("GET", sink.lastMethod)
        assertEquals(200, sink.lastStatus)
        assertFalse(sink.lastFailed!!)
    }

    @Test
    fun `route template falls back to templated path when there is no Retrofit Invocation`() {
        val sink = RecordingSink()
        val client =
            OkHttpClient
                .Builder()
                .eventListenerFactory(TelemetryEventListenerFactory(sink))
                .build()
        server.enqueue(MockResponse(code = 200, body = "ok"))

        // A hand-written OkHttp call (no Retrofit `Invocation` tag) carrying a numeric id, a
        // long hex id and a UUID — exactly the shapes a REST path is made of.
        val path = "/v1/users/12345/orders/deadbeefdeadbeef/devices/3f1b8c9a-1d2e-4f5a-8b6c-9d0e1f2a3b4c"
        client.newCall(Request.Builder().url(server.url(path)).build()).execute().close()

        // Cardinality stays bounded and no real id reaches the sink.
        assertEquals("/v1/users/{id}/orders/{id}/devices/{id}", sink.lastRouteTemplate)
    }

    @Test
    fun `route template keeps static path segments`() {
        val sink = RecordingSink()
        val client =
            OkHttpClient
                .Builder()
                .eventListenerFactory(TelemetryEventListenerFactory(sink))
                .build()
        server.enqueue(MockResponse(code = 200, body = "ok"))

        client.newCall(Request.Builder().url(server.url("/v2/account/me")).build()).execute().close()

        assertEquals("/v2/account/me", sink.lastRouteTemplate)
    }

    @Test
    fun `reports failure when the server is unreachable`() {
        val sink = RecordingSink()
        val client =
            OkHttpClient
                .Builder()
                .eventListenerFactory(TelemetryEventListenerFactory(sink))
                .build()
        server.close()

        runCatching {
            client.newCall(Request.Builder().url(server.url("/ping")).build()).execute()
        }

        assertEquals(1, sink.reportCount)
        assertTrue(sink.lastFailed!!)
    }
}
