package io.sanato.appkit.im.transport.feishu

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.EnvelopeDirection
import io.sanato.appkit.core.im.ImControlCodec
import io.sanato.appkit.core.im.ImControlFrame
import io.sanato.appkit.core.im.ImControlOp
import io.sanato.appkit.core.im.ImEnvelope
import io.sanato.appkit.core.im.ImEnvelopeCodec
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.ImOrigin
import io.sanato.appkit.core.im.ImTransportState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class FeishuTransportTest {
    private val config =
        FeishuTransportConfig
            .Builder(
                messageChatId = "oc_msg",
                controlChatId = "oc_ctl",
                selfDeviceId = "dev_a",
            ).build()

    private val credentials =
        StaticFeishuCredentialProvider(FeishuCredentials.TenantApp(appId = "cli_a", appSecret = "secret"))

    @Test
    fun `send posts the compact envelope json as text with the cmid as uuid`() =
        runTest {
            val api = FakeFeishuApi()
            val transport = FeishuTransport(config, credentials, api, backgroundScope)

            val result = transport.send(c2sEnvelope("cli_1", sealed = byteArrayOf(1, 2, 3)))
            assertTrue(result is AppResult.Success)

            val posted = api.posts.single()
            assertEquals("oc_msg", posted.chatId)
            assertEquals("cli_1", posted.uuid)
            val decoded = ImEnvelopeCodec.decode(posted.text)!!
            assertEquals("cli_1", decoded.clientMessageId)
            assertEquals(EnvelopeDirection.C2S, decoded.direction)
            // The text is the sealed envelope JSON; the payload bytes must not be raw.
            assertTrue(posted.text.contains("\"sealed\":\""))
        }

    @Test
    fun `sending an s2c envelope is rejected`() =
        runTest {
            val transport = FeishuTransport(config, credentials, FakeFeishuApi(), backgroundScope)
            val result =
                transport.send(
                    c2sEnvelope("cli_1", byteArrayOf(1)).let { it.copyDirection(EnvelopeDirection.S2C) },
                )
            assertTrue(result is AppResult.Failure)
            assertTrue((result as AppResult.Failure).error is ImError.Protocol)
        }

    @Test
    fun `an envelope over the text cap is rejected before hitting feishu`() =
        runTest {
            val api = FakeFeishuApi()
            val small = FeishuTransportConfig.Builder("oc_msg", "oc_ctl", "dev_a").setMaxTextLength(40).build()
            val transport = FeishuTransport(small, credentials, api, backgroundScope)

            val result = transport.send(c2sEnvelope("cli_1", ByteArray(64)))
            assertTrue(result is AppResult.Failure)
            assertTrue((result as AppResult.Failure).error is ImError.ContentTooLarge)
            assertEquals(0, api.posts.size)
        }

    @Test
    fun `a cmid longer than the uuid limit is rejected rather than truncated`() =
        runTest {
            val api = FakeFeishuApi()
            val transport = FeishuTransport(config, credentials, api, backgroundScope)
            val tooLong = "cli_" + "A".repeat(FeishuApi.MAX_UUID_LENGTH)

            val result = transport.send(c2sEnvelope(tooLong, byteArrayOf(1)))
            assertTrue(result is AppResult.Failure)
            assertEquals("CMID_TOO_LONG", ((result as AppResult.Failure).error as ImError.Protocol).code)
            assertEquals(0, api.posts.size)
        }

    @Test
    fun `polling emits only this device's s2c envelopes`() =
        runTest {
            val api = FakeFeishuApi()
            api.historyPages +=
                listOf(
                    feishuMessage("om_1", 1_000L, ImEnvelopeCodec.encode(s2cEnvelope("srv_1", toDeviceId = "dev_a"))),
                    feishuMessage(
                        "om_2",
                        2_000L,
                        ImEnvelopeCodec.encode(s2cEnvelope("srv_2", toDeviceId = "dev_other")),
                    ),
                    feishuMessage("om_3", 3_000L, ImEnvelopeCodec.encode(c2sEnvelope("mine", byteArrayOf(9)))),
                    feishuMessage("om_4", 4_000L, "human chatter"),
                )
            val pollScope = CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher(testScheduler))
            val transport = FeishuTransport(config, credentials, api, pollScope)
            val received = mutableListOf<ImEnvelope>()
            // Subscribe before connecting: a replay-0 SharedFlow drops emissions that
            // have no collector yet.
            pollScope.launch { transport.incoming.collect { received += it } }

            transport.connect()
            assertEquals(ImTransportState.Connected, transport.state.value)
            testScheduler.advanceTimeBy(config.pollIntervalMillis + 1_000L)
            testScheduler.runCurrent()
            transport.close()
            pollScope.cancel()

            assertEquals(listOf("srv_1"), received.map { it.clientMessageId })
            // The inclusive `start_time` is advanced to the last seen second (4 s)
            // on the next poll, so the same messages are not re-fetched blind.
            assertTrue(api.historyRequests.any { it.startTimeSeconds == 4L })
        }

    @Test
    fun `same-second messages are deduped by message id, not re-emitted`() =
        runTest {
            val api = FakeFeishuApi()
            val same =
                feishuMessage("om_dup", 5_000L, ImEnvelopeCodec.encode(s2cEnvelope("srv_dup", toDeviceId = "dev_a")))
            api.historyPages += listOf(same)
            api.historyPages += listOf(same)
            val pollScope = CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher(testScheduler))
            val transport = FeishuTransport(config, credentials, api, pollScope)
            val received = mutableListOf<ImEnvelope>()
            pollScope.launch { transport.incoming.collect { received += it } }

            transport.connect()
            testScheduler.advanceTimeBy(config.pollIntervalMillis * 2 + 1_000L)
            testScheduler.runCurrent()
            transport.close()
            pollScope.cancel()

            assertEquals(1, received.size)
        }

    @Test
    fun `control channel correlates nonce and expected op`() =
        runTest {
            val api = FakeFeishuApi()
            val channel = FeishuControlChannel(config.copyWithControlPoll(200L), api)
            val request =
                ImControlFrame
                    .Builder(ImControlOp.SessionRequest, "dev_a", "n1")
                    .setTs(10_000L)
                    .build()
            api.historyPages +=
                listOf(
                    feishuMessage("om_x", 9_000L, "{not a control frame}"),
                    feishuMessage(
                        "om_y",
                        10_000L,
                        ImControlCodec.encode(
                            ImControlFrame
                                .Builder(ImControlOp.SessionResponse, "dev_a", "n1")
                                .setTargetDeviceId("dev_a")
                                .setBody(mapOf("sessionId" to "sess_1", "dskId" to "7"))
                                .build(),
                        ),
                    ),
                )

            val response = channel.request(request, timeoutMillis = 1_000L)
            assertTrue(response is AppResult.Success)
            assertEquals("sess_1", (response as AppResult.Success).data.body["sessionId"])
            assertEquals("7", response.data.body["dskId"])
            // The request was posted to the *control* chat, never the message one.
            assertEquals("oc_ctl", api.posts.single().chatId)
        }

    @Test
    fun `control timeout is a protocol error, not a hang`() =
        runTest {
            val api = FakeFeishuApi()
            val channel = FeishuControlChannel(config.copyWithControlPoll(200L), api)
            val result =
                channel.request(
                    ImControlFrame.Builder(ImControlOp.SessionRequest, "dev_a", "n1").build(),
                    timeoutMillis = 400L,
                )
            assertTrue(result is AppResult.Failure)
            assertEquals("CONTROL_TIMEOUT", ((result as AppResult.Failure).error as ImError.Protocol).code)
        }

    @Test
    fun `control channel ignores spoofed matching-nonce frames rejected by accept predicate`() =
        runTest {
            val api = FakeFeishuApi()
            val channel = FeishuControlChannel(config.copyWithControlPoll(200L), api)
            val request = ImControlFrame.Builder(ImControlOp.SessionRequest, "dev_a", "n1").setTs(10L).build()
            api.historyPages +=
                listOf(
                    feishuMessage(
                        "om_forged",
                        20_000L,
                        ImControlCodec.encode(
                            ImControlFrame
                                .Builder(ImControlOp.SessionResponse, "attacker", "n1")
                                .setTargetDeviceId("dev_a")
                                .setBody(mapOf("sessionId" to "spoofed"))
                                .setSignature("bad")
                                .build(),
                        ),
                    ),
                    feishuMessage(
                        "om_real",
                        21_000L,
                        ImControlCodec.encode(
                            ImControlFrame
                                .Builder(ImControlOp.SessionResponse, "srv", "n1")
                                .setTargetDeviceId("dev_a")
                                .setBody(mapOf("sessionId" to "real"))
                                .setSignature("good")
                                .build(),
                        ),
                    ),
                )

            val response = channel.request(request, timeoutMillis = 1_000L) { it.sig == "good" }
            assertTrue(response is AppResult.Success)
            assertEquals("real", (response as AppResult.Success).data.body["sessionId"])
        }

    @Test
    fun `credentials toString is redacted`() {
        val app = FeishuCredentials.TenantApp(appId = "cli_a", appSecret = "super-secret-value")
        assertTrue(!app.toString().contains("super-secret"))
        val token = FeishuCredentials.AccessToken(accessToken = "t-super-secret", expiresAtMillis = 1L)
        assertTrue(!token.toString().contains("t-super"))
        assertEquals("****", FeishuCredentials.redact("abc"))
    }

    // ── fixtures ──────────────────────────────────────────────────────

    private fun c2sEnvelope(
        cmid: String,
        sealed: ByteArray,
    ): ImEnvelope =
        ImEnvelope
            .Builder("feishu:oc_msg", cmid, sealed)
            .setDirection(EnvelopeDirection.C2S)
            .setFrom("owner", "dev_a")
            .setOrigin(ImOrigin.Client)
            .setClientSentAtMillis(1L)
            .setContentType("text")
            .build()

    private fun s2cEnvelope(
        cmid: String,
        toDeviceId: String,
    ): ImEnvelope =
        ImEnvelope
            .Builder("feishu:oc_msg", cmid, byteArrayOf(4, 5, 6))
            .setDirection(EnvelopeDirection.S2C)
            .setId("msg_$cmid")
            .setFrom("srv", "")
            .setToDeviceId(toDeviceId)
            .setOrigin(ImOrigin.Server)
            .setClientSentAtMillis(1L)
            .setContentType("text")
            .build()

    private fun feishuMessage(
        messageId: String,
        createTimeMillis: Long,
        text: String,
    ): FeishuMessage =
        FeishuMessage
            .Builder(messageId)
            .setText(text)
            .setMsgType("text")
            .setCreateTimeMillis(createTimeMillis)
            .build()
}

/** The few conveniences the tests need beyond the production API. */
private fun FeishuTransportConfig.copyWithControlPoll(millis: Long): FeishuTransportConfig =
    FeishuTransportConfig
        .Builder(messageChatId, controlChatId, selfDeviceId)
        .setControlPollIntervalMillis(millis)
        .setPollIntervalMillis(1_000L)
        .build()

private fun ImEnvelope.copyDirection(direction: EnvelopeDirection): ImEnvelope =
    ImEnvelope
        .Builder(conversationId, clientMessageId, sealed)
        .setDirection(direction)
        .setFrom(fromUserId, fromDeviceId)
        .setToDeviceId(toDeviceId)
        .setOrigin(origin)
        .setClientSentAtMillis(clientSentAtMillis)
        .setContentType(contentType)
        .build()

internal class FakeFeishuApi : FeishuApi {
    class Post(
        val chatId: String,
        val text: String,
        val uuid: String?,
    )

    class HistoryRequest(
        val chatId: String,
        val startTimeSeconds: Long?,
    )

    val posts = mutableListOf<Post>()
    val historyRequests = mutableListOf<HistoryRequest>()
    val postResults = ArrayDeque<AppResult<String>>()
    val historyPages = ArrayDeque<List<FeishuMessage>>()
    val historyResults = ArrayDeque<AppResult<List<FeishuMessage>>>()
    var botResult: AppResult<FeishuBot> =
        AppResult.Success(
            FeishuBot
                .Builder()
                .setAppName("im-bot")
                .setOpenId("ou_bot")
                .build(),
        )

    override suspend fun sendText(
        chatId: String,
        text: String,
        uuid: String?,
    ): AppResult<String> {
        postResults.removeFirstOrNull()?.let { return it }
        posts += Post(chatId, text, uuid)
        return AppResult.Success("om_${posts.size}")
    }

    override suspend fun history(
        chatId: String,
        startTimeSeconds: Long?,
        limit: Int,
    ): AppResult<List<FeishuMessage>> {
        historyRequests += HistoryRequest(chatId, startTimeSeconds)
        return historyResults.removeFirstOrNull() ?: AppResult.Success(historyPages.removeFirstOrNull().orEmpty())
    }

    override suspend fun botInfo(): AppResult<FeishuBot> = botResult
}
