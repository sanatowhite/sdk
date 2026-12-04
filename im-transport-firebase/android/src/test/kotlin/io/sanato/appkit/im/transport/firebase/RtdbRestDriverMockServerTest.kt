package io.sanato.appkit.im.transport.firebase

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.EnvelopeDirection
import io.sanato.appkit.core.im.ImEnvelope
import io.sanato.appkit.core.im.ImEnvelopeCodec
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.ImOrigin
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.Headers.Companion.headersOf
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class RtdbRestDriverMockServerTest {
    private lateinit var server: MockWebServer
    private lateinit var driver: RtdbRestDriver

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        val config =
            FirebaseTransportConfig
                .Builder("https://placeholder.firebaseio.com", "u_owner", "dev_a")
                .build()
        driver =
            RtdbRestDriver.forTesting(
                config = config,
                tokens = FirebaseIdTokenProvider { AppResult.Success("firebase-id-token-123") },
                baseUrl = server.url("/").toString(),
            )
    }

    @After
    fun tearDown() {
        server.close()
    }

    @Test
    fun `observe sends auth token and startAfter query and expands initial root snapshot map in key order`() =
        runBlocking {
            val env1 = ImEnvelopeCodec.encode(s2cEnvelope("srv_1", 1))
            val env2 = ImEnvelopeCodec.encode(s2cEnvelope("srv_2", 2))
            val sseBody =
                buildString {
                    append("event: put\n")
                    append("data: {\"path\":\"/\",\"data\":{\"000000000002\":$env2,\"000000000001\":$env1}}\n\n")
                    append("event: keep-alive\n")
                    append("data: null\n\n")
                }
            server.enqueue(
                MockResponse(
                    code = 200,
                    headers = headersOf("Content-Type", "text/event-stream"),
                    body = sseBody,
                ),
            )

            val nodes = driver.observe("s2c/u_owner/dev_a", startAfterKey = "000000000000").toList()

            val recorded = server.takeRequest()
            assertEquals("text/event-stream", recorded.headers["Accept"])
            assertEquals("firebase-id-token-123", recorded.url.queryParameter("auth"))
            assertEquals("\"\$key\"", recorded.url.queryParameter("orderBy"))
            assertEquals("\"000000000000\"", recorded.url.queryParameter("startAfter"))

            assertEquals(2, nodes.size)
            assertEquals("s2c/u_owner/dev_a/000000000001", nodes[0].relativePath)
            assertEquals("srv_1", ImEnvelopeCodec.decode(nodes[0].json!!)!!.clientMessageId)
            assertEquals("s2c/u_owner/dev_a/000000000002", nodes[1].relativePath)
            assertEquals("srv_2", ImEnvelopeCodec.decode(nodes[1].json!!)!!.clientMessageId)
        }

    @Test
    fun `observe terminates with NotAuthenticated on Firebase auth_revoked SSE event`() =
        runBlocking {
            server.enqueue(
                MockResponse(
                    code = 200,
                    headers = headersOf("Content-Type", "text/event-stream"),
                    body = "event: auth_revoked\ndata: credential is no longer valid\n\n",
                ),
            )

            val error =
                runCatching { driver.observe("s2c/u_owner/dev_a").toList() }
                    .exceptionOrNull()
            assertTrue("expected NotAuthenticated, got $error", error is ImError.NotAuthenticated)
        }

    @Test
    fun `put distinguishes RTDB Permission denied from expired auth token`() =
        runBlocking {
            server.enqueue(MockResponse(code = 401, body = "{\"error\":\"Permission denied\"}"))
            val perm = driver.put("c2s/u_owner/cli_1", "{}")
            assertTrue(perm is AppResult.Failure)
            assertEquals(
                RtdbRestDriver.PERMISSION_DENIED_CODE,
                ((perm as AppResult.Failure).error as ImError.Protocol).code,
            )

            server.enqueue(MockResponse(code = 401, body = "{\"error\":\"Auth token is expired\"}"))
            val expired = driver.put("c2s/u_owner/cli_1", "{}")
            assertTrue(expired is AppResult.Failure)
            assertTrue((expired as AppResult.Failure).error is ImError.NotAuthenticated)
        }

    private fun s2cEnvelope(
        cmid: String,
        syncSeq: Long,
    ): ImEnvelope =
        ImEnvelope
            .Builder("fb:owner:main", cmid, byteArrayOf(4, 5, 6))
            .setDirection(EnvelopeDirection.S2C)
            .setId("msg_$cmid")
            .setFrom("srv", "")
            .setToDeviceId("dev_a")
            .setOrigin(ImOrigin.Server)
            .setSeq(syncSeq)
            .setSyncSeq(syncSeq)
            .setClientSentAtMillis(100L)
            .setContentType("text")
            .build()
}
