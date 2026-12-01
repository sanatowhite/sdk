package io.sanato.apptemplate.demo

import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.net.InetSocketAddress
import java.net.Socket

/**
 * The demo's only HTTP peer, exercised without a device: it is plain `java.net`, so the routes the
 * capability rows depend on are testable on the JVM. A wrong status here silently turns a row into
 * a `FAIL` on a real device, which is a slow way to find out.
 *
 * `OkHttpClient()` is built bare (not `HttpClientFactory.okHttpClient()`) on purpose: that factory
 * installs `RetryInterceptor`, which would retry the 500s and the 429 this test counts.
 */
class LoopbackServerTest {
    private lateinit var server: LoopbackServer
    private val client = OkHttpClient()

    @Before
    fun setUp() {
        server = LoopbackServer().start()
    }

    @After
    fun tearDown() {
        server.stop()
    }

    @Test
    fun `ok route answers 200 with a json body`() {
        val response = client.call("${server.baseUrl}/ok")
        assertEquals(200, response.code)
        assertEquals("""{"ok":true}""", response.body)
    }

    @Test
    fun `retry route answers 500 twice and then 200`() {
        assertEquals(500, client.call("${server.baseUrl}/retry").code)
        assertEquals(500, client.call("${server.baseUrl}/retry").code)
        assertEquals(200, client.call("${server.baseUrl}/retry").code)
        assertEquals(3, server.retryHits.get())
    }

    @Test
    fun `limited route answers 429 with retry-after once`() {
        val limited = client.call("${server.baseUrl}/limited")
        assertEquals(429, limited.code)
        assertEquals("1", limited.retryAfter)
        assertEquals(200, client.call("${server.baseUrl}/limited").code)
        assertEquals(2, server.rateLimitHits.get())
    }

    @Test
    fun `auth route rejects the stale token and accepts the fresh one`() {
        val stale = client.call("${server.baseUrl}/auth", auth = "Bearer ${LoopbackServer.STALE_TOKEN}")
        assertEquals(401, stale.code)
        val fresh = client.call("${server.baseUrl}/auth", auth = "Bearer ${LoopbackServer.FRESH_TOKEN}")
        assertEquals(200, fresh.code)
        assertEquals(2, server.authHits.get())
        assertEquals(1, server.authorizedHits.get())
    }

    @Test
    fun `download route advertises ranges and answers a range request with 206`() {
        val full = client.call("${server.baseUrl}/download")
        assertEquals(200, full.code)
        assertEquals(LoopbackServer.PAYLOAD_BYTES.toString(), full.contentLength)

        val offset = 65_536
        val partial = client.call("${server.baseUrl}/download", range = "bytes=$offset-")
        assertEquals(206, partial.code)
        assertEquals(
            "bytes $offset-${LoopbackServer.PAYLOAD_BYTES - 1}/${LoopbackServer.PAYLOAD_BYTES}",
            partial.contentRange,
        )
        assertEquals((LoopbackServer.PAYLOAD_BYTES - offset).toString(), partial.contentLength)
        assertEquals(2, server.downloadParts.get())
    }

    @Test
    fun `web socket route completes the handshake and sends one text frame`() {
        Socket().use { socket ->
            socket.connect(InetSocketAddress(LoopbackServer.LOOPBACK_HOST, server.port), CONNECT_TIMEOUT_MILLIS)
            socket.soTimeout = READ_TIMEOUT_MILLIS
            val request =
                "GET /ws HTTP/1.1\r\n" +
                    "Host: ${LoopbackServer.LOOPBACK_HOST}:${server.port}\r\n" +
                    "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
                    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
                    "Sec-WebSocket-Version: 13\r\n\r\n"
            socket.getOutputStream().apply {
                write(request.toByteArray())
                flush()
            }

            val head = StringBuilder()
            while (!head.endsWith("\r\n\r\n")) {
                val next = socket.getInputStream().read()
                if (next < 0) break
                head.append(next.toChar())
            }
            assertTrue("handshake was not accepted: $head", head.startsWith("HTTP/1.1 101"))
            // RFC 6455 §1.3 test vector for the sample key above.
            assertTrue("wrong Sec-WebSocket-Accept: $head", head.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))

            val input = socket.getInputStream()
            val opcode = input.read()
            val length = input.read()
            val payload = ByteArray(length)
            input.readFully(payload)
            assertEquals("a text frame must have opcode 0x81", 0x81, opcode)
            assertTrue(payload.decodeToString().contains("hello"))
        }
        assertEquals(1, server.webSocketSessions.get())
    }

    private fun java.io.InputStream.readFully(buffer: ByteArray) {
        var read = 0
        while (read < buffer.size) {
            val count = read(buffer, read, buffer.size - read)
            if (count < 0) break
            read += count
        }
    }

    private class Reply(
        val code: Int,
        val body: String,
        val contentLength: String?,
        val contentRange: String?,
        val retryAfter: String?,
    )

    private fun OkHttpClient.call(
        url: String,
        auth: String? = null,
        range: String? = null,
    ): Reply {
        val builder = Request.Builder().url(url)
        auth?.let { builder.header("Authorization", it) }
        range?.let { builder.header("Range", it) }
        return newCall(builder.build()).execute().use { response ->
            Reply(
                code = response.code,
                body = response.body.string(),
                contentLength = response.header("Content-Length"),
                contentRange = response.header("Content-Range"),
                retryAfter = response.header("Retry-After"),
            )
        }
    }

    private companion object {
        const val CONNECT_TIMEOUT_MILLIS = 2_000
        const val READ_TIMEOUT_MILLIS = 5_000
    }
}
