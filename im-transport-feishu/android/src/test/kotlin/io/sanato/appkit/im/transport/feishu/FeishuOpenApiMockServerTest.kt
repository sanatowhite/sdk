package io.sanato.appkit.im.transport.feishu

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

class FeishuOpenApiMockServerTest {
    private lateinit var server: MockWebServer
    private lateinit var api: FeishuOpenApi

    private val credentials =
        StaticFeishuCredentialProvider(FeishuCredentials.TenantApp(appId = "cli_a", appSecret = "secret"))

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        api =
            FeishuOpenApi(
                credentials = credentials,
                baseUrl = server.url("/open-apis/").toString(),
                clock = { 1_000_000L },
            )
    }

    @After
    fun tearDown() {
        server.close()
    }

    @Test
    fun `tenant token is fetched once and reused, and uuid carries the cmid`() =
        runBlocking {
            server.enqueue(
                MockResponse(
                    code = 200,
                    body = """{"code":0,"msg":"ok","tenant_access_token":"t-cached","expire":7200}""",
                ),
            )
            server.enqueue(MockResponse(code = 200, body = """{"code":0,"data":{"message_id":"om_1"}}"""))
            server.enqueue(MockResponse(code = 200, body = """{"code":0,"data":{"message_id":"om_2"}}"""))

            assertEquals("om_1", (api.sendText("oc_chat", "hello", uuid = "cli_1") as AppResult.Success).data)
            assertEquals("om_2", (api.sendText("oc_chat", "hello2", uuid = "cli_2") as AppResult.Success).data)

            val tokenRequest = server.takeRequest()
            assertTrue(tokenRequest.url.toString().endsWith("/auth/v3/tenant_access_token/internal"))
            assertTrue(
                tokenRequest.body
                    ?.utf8()
                    .orEmpty()
                    .contains("\"app_id\":\"cli_a\""),
            )

            val first = server.takeRequest()
            assertEquals("POST", first.method)
            assertTrue(first.url.toString().contains("/open-apis/im/v1/messages"))
            assertTrue(first.url.toString().contains("receive_id_type=chat_id"))
            assertEquals("Bearer t-cached", first.headers["Authorization"])
            val firstBody = first.body?.utf8().orEmpty()
            assertTrue("msg_type must be text: $firstBody", firstBody.contains("\"msg_type\":\"text\""))
            assertTrue("uuid must be the cmid: $firstBody", firstBody.contains("\"uuid\":\"cli_1\""))

            // Only the two sends hit the wire after the one token fetch: nothing re-minted it.
            assertEquals(3, server.requestCount)
        }

    @Test
    fun `an invalidated tenant token is refreshed exactly once and the call retried`() =
        runBlocking {
            // 1) the initial token fetch, 2) the send rejected because the token was
            // revoked out of band, 3) the forced refresh, 4) the retried send.
            server.enqueue(
                MockResponse(
                    code = 200,
                    body = """{"code":0,"msg":"ok","tenant_access_token":"t-stale","expire":7200}""",
                ),
            )
            server.enqueue(MockResponse(code = 200, body = """{"code":99991663,"msg":"invalid token"}"""))
            server.enqueue(
                MockResponse(
                    code = 200,
                    body = """{"code":0,"msg":"ok","tenant_access_token":"t-fresh","expire":7200}""",
                ),
            )
            server.enqueue(MockResponse(code = 200, body = """{"code":0,"data":{"message_id":"om_1"}}"""))

            val result = api.sendText("oc_chat", "hello", uuid = "cli_1")
            assertTrue(result is AppResult.Success)
            assertEquals(4, server.requestCount)
        }

    @Test
    fun `429 maps Retry-After seconds to millis and 230002 is a channel error`() =
        runBlocking {
            server.enqueue(
                MockResponse(
                    code = 200,
                    body = """{"code":0,"msg":"ok","tenant_access_token":"t-x","expire":7200}""",
                ),
            )
            server.enqueue(MockResponse(code = 429, headers = headersOf("Retry-After", "7")))
            val limited = api.sendText("oc_chat", "hi", uuid = "cli_1")
            assertTrue(limited is AppResult.Failure)
            assertEquals(7_000L, ((limited as AppResult.Failure).error as ImError.RateLimited).retryAfterMillis)

            server.enqueue(MockResponse(code = 200, body = """{"code":230002,"msg":"bot not in group"}"""))
            val missing = api.sendText("oc_missing", "hi", uuid = "cli_2")
            assertTrue(missing is AppResult.Failure)
            val err = (missing as AppResult.Failure).error as ImError.ChannelUnavailable
            assertEquals("oc_missing", err.channelId)
            assertEquals("feishu_230002", err.reason)
        }

    @Test
    fun `history uses second-granularity start_time, follows page_token and extracts body text`() =
        runBlocking {
            server.enqueue(
                MockResponse(
                    code = 200,
                    body = """{"code":0,"msg":"ok","tenant_access_token":"t-x","expire":7200}""",
                ),
            )
            server.enqueue(
                MockResponse(
                    code = 200,
                    body =
                        """
                        {
                          "code": 0,
                          "data": {
                            "has_more": true,
                            "page_token": "page_2",
                            "items": [{
                              "message_id": "om_2",
                              "msg_type": "text",
                              "create_time": "2000",
                              "chat_id": "oc_chat",
                              "sender": {"id": "cli_bot", "sender_type": "app"},
                              "body": {"content": "{\"text\":\"second\"}"}
                            }]
                          }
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
                          "code": 0,
                          "data": {
                            "has_more": false,
                            "items": [{
                              "message_id": "om_1",
                              "msg_type": "text",
                              "create_time": "1000",
                              "chat_id": "oc_chat",
                              "sender": {"id": "ou_user", "sender_type": "user"},
                              "body": {"content": "{\"text\":\"first\"}"}
                            }, {
                              "message_id": "om_0",
                              "msg_type": "image",
                              "create_time": "900",
                              "body": {"content": "{\"image_key\":\"img\"}"}
                            }]
                          }
                        }
                        """.trimIndent(),
                ),
            )

            val result = api.history("oc_chat", startTimeSeconds = 1L, limit = 50)
            assertTrue(result is AppResult.Success)
            val messages = (result as AppResult.Success).data
            assertEquals(listOf("om_2", "om_1", "om_0"), messages.map { it.messageId })
            assertEquals("second", messages[0].text)
            assertEquals(1_000L, messages[1].createTimeMillis)
            assertEquals(null, messages[2].text)
            assertEquals("app", messages[0].senderType)

            server.takeRequest() // token
            val page1 = server.takeRequest()
            assertTrue(page1.url.toString().contains("start_time=1"))
            assertTrue(page1.url.toString().contains("sort_type=ByCreateTimeAsc"))
            assertTrue(page1.url.toString().contains("container_id=oc_chat"))
            val page2 = server.takeRequest()
            assertTrue(
                "second page must pass page_token: ${page2.url}",
                page2.url.toString().contains("page_token=page_2"),
            )
        }

    @Test
    fun `bot info proves the token and is parsed`() =
        runBlocking {
            server.enqueue(
                MockResponse(
                    code = 200,
                    body = """{"code":0,"msg":"ok","tenant_access_token":"t-x","expire":7200}""",
                ),
            )
            server.enqueue(
                MockResponse(
                    code = 200,
                    body = """{"code":0,"bot":{"app_name":"im-bot","open_id":"ou_bot","tenant_key":"tk"}}""",
                ),
            )

            val bot = api.botInfo()
            assertTrue(bot is AppResult.Success)
            assertEquals("im-bot", (bot as AppResult.Success).data.appName)
            assertEquals("ou_bot", bot.data.openId)
        }
}
