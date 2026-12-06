package io.sanato.appkit.im.transport.relay

import io.sanato.appkit.core.im.EnvelopeDirection
import io.sanato.appkit.core.im.ImEnvelope
import io.sanato.appkit.core.im.ImEnvelopeCodec
import io.sanato.appkit.core.im.crypto.InMemoryImDeviceKeyStore
import io.sanato.appkit.core.im.crypto.Ime1Transcript
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import mockwebserver3.MockResponse
import okhttp3.Headers.Companion.headersOf
import mockwebserver3.MockWebServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The direct transport is the one that has to prove itself against a **signed** server, so these
 * tests assert the two things that would silently break interop: the signature headers the hub
 * verifies, and the SSE frame shape it emits.
 */
class RelayTransportTest {
    private val keys = InMemoryImDeviceKeyStore.generate()
    private val hostId = "8F3A2B1C4D5E6F70"

    private fun config(base: String) =
        RelayConfig(
            baseURL = base,
            deviceId = "dev_test",
            userId = "admin",
            conversationId = "dm:$hostId:dev_test",
            hostId = hostId,
            serverKeyId = "sik_1",
            hostPublicKeyBase64 = "",
            pollIntervalMillis = 50,
        )

    @Test
    fun `send signs the request with the V2 transcript`() {
        val server = MockWebServer()
        server.enqueue(MockResponse(code = 202, body = """{"id":"msg_1","seq":1,"sync_seq":1}"""))
        server.start()
        try {
            val transport = RelayTransport(config(server.url("/").toString().trimEnd('/')), keys)
            val envelope =
                ImEnvelope
                    .Builder("dm:$hostId:dev_test", "cli_1", ByteArray(8) { 1 })
                    .setDirection(EnvelopeDirection.C2S)
                    .build()
            runBlocking { transport.send(envelope) }

            val recorded = server.takeRequest()
            assertEquals("POST", recorded.method)
            assertEquals("/im/v1/messages", recorded.url.encodedPath)
            // The hub rejects an unsigned call, so the headers *are* the contract.
            assertEquals("dev_test", recorded.headers["X-Im-Device"])
            assertTrue((recorded.headers["X-Im-Sig"] ?: "").isNotEmpty())
            assertTrue((recorded.headers["X-Im-Nonce"] ?: "").isNotEmpty())
            assertTrue((recorded.headers["X-Im-Seq"] ?: "").isNotEmpty())
            // The body must be the same outer JSON the carrier transports post.
            assertTrue(recorded.body?.utf8().orEmpty().contains("\"cmid\":\"cli_1\""))
        } finally {
            server.close()
        }
    }

    @Test
    fun `stream delivers an s2c envelope`() {
        val server = MockWebServer()
        val envelope =
            ImEnvelope
                .Builder("dm:$hostId:dev_test", "srv_1", ByteArray(4) { 7 })
                .setDirection(EnvelopeDirection.S2C)
                .setSeq(3)
                .setSyncSeq(3)
                .build()
        val body =
            "event: envelope\ndata: ${ImEnvelopeCodec.encode(envelope)}\n\n" +
                "event: watermark\ndata: {\"sync_seq\":3}\n\n"
        // The probe is a plain GET; the stream is the second request on the same connection pool.
        server.enqueue(MockResponse(code = 200, body = """{"items":[],"next_after_sync_seq":0}"""))
        server.enqueue(
            MockResponse(
                code = 200,
                headers = headersOf("Content-Type", "text/event-stream"),
                body = body,
            ),
        )
        server.start()
        try {
            val transport = RelayTransport(config(server.url("/").toString().trimEnd('/')), keys)
            runBlocking {
                // `incoming` has no replay buffer, so the collector must be attached before the
                // stream can deliver — otherwise the first frame is emitted into an empty flow and
                // the test hangs waiting for a frame that already went by.
                val received =
                    async(start = CoroutineStart.UNDISPATCHED) {
                        withTimeout(5_000) { transport.incoming.first() }
                    }
                transport.connect()
                val envelope = received.await()
                assertEquals("srv_1", envelope.clientMessageId)
                assertEquals(EnvelopeDirection.S2C, envelope.direction)
                transport.close()
            }
        } finally {
            server.close()
        }
    }
}
