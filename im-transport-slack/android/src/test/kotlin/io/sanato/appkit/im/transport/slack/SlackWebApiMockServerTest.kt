package io.sanato.appkit.im.transport.slack

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImError
import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.Headers.Companion.headersOf
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class SlackWebApiMockServerTest {
    private lateinit var server: MockWebServer
    private lateinit var api: SlackWebApi

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        api =
            SlackWebApi(
                baseUrl = server.url("/api/").toString(),
                credentials = StaticSlackCredentialProvider(SlackCredentials.BotToken("xoxb-test", "T1", "B1")),
            )
    }

    @After
    fun tearDown() {
        server.close()
    }

    @Test
    fun `history sends include_all_metadata=true and follows next_cursor pagination`() =
        runBlocking {
            server.enqueue(
                MockResponse(
                    code = 200,
                    body =
                        """
                        {
                          "ok": true,
                          "messages": [{"ts": "2.0", "text": "m2", "metadata": {"event_type": "im_sdk_msg", "event_payload": {"cmid": "c2"}}}],
                          "response_metadata": {"next_cursor": "cur_page_2"}
                        }
                        """.trimIndent(),
                ),
            )
            server.enqueue(
                MockResponse(
                    code = 200,
                    body =
                        """
                        {
                          "ok": true,
                          "messages": [{"ts": "1.0", "text": "m1"}],
                          "response_metadata": {"next_cursor": ""}
                        }
                        """.trimIndent(),
                ),
            )

            val result = api.history("C_msg", oldestExclusive = "0.5", limit = 50)
            assertTrue(result is AppResult.Success)
            val messages = (result as AppResult.Success).data
            assertEquals(listOf("2.0", "1.0"), messages.map { it.ts })
            assertEquals("c2", messages.first().metadata["cmid"])

            val req1 = server.takeRequest()
            val body1 = req1.body?.utf8().orEmpty()
            assertTrue("must request metadata: $body1", body1.contains("include_all_metadata=true"))
            assertTrue(body1.contains("oldest=0.5"))

            val req2 = server.takeRequest()
            val body2 = req2.body?.utf8().orEmpty()
            assertTrue("second page must pass cursor: $body2", body2.contains("cursor=cur_page_2"))
        }

    @Test
    fun `429 maps Retry-After seconds to millis and channel_not_found carries real channelId`() =
        runBlocking {
            server.enqueue(MockResponse(code = 429, headers = headersOf("Retry-After", "7")))
            val limited = api.history("C_msg", oldestExclusive = null)
            assertTrue(limited is AppResult.Failure)
            assertEquals(7_000L, ((limited as AppResult.Failure).error as ImError.RateLimited).retryAfterMillis)

            server.enqueue(MockResponse(code = 200, body = """{"ok":false,"error":"channel_not_found"}"""))
            val missing = api.postMessage("C_missing", "hi", "im_sdk_msg", emptyMap())
            assertTrue(missing is AppResult.Failure)
            val err = (missing as AppResult.Failure).error as ImError.ChannelUnavailable
            assertEquals("C_missing", err.channelId)
            assertEquals("channel_not_found", err.reason)
        }
}
