package io.sanato.appkit.im.transport.slack

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.EnvelopeDirection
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
class SlackTransportTest {
    private val config =
        SlackTransportConfig
            .Builder(
                messageChannelId = "C_msg",
                controlChannelId = "C_ctl",
                selfDeviceId = "dev_a",
            ).build()

    private val credentials = StaticSlackCredentialProvider(SlackCredentials.BotToken("xoxb-secret", "T1", "B1"))

    @Test
    fun `send posts the compact envelope json plus metadata, never plaintext`() =
        runTest {
            val api = FakeSlackApi()
            val transport = SlackTransport(config, credentials, api, backgroundScope)

            val result = transport.send(c2sEnvelope("cli_1", sealed = byteArrayOf(1, 2, 3)))
            assertTrue(result is AppResult.Success)

            val posted = api.posts.single()
            assertEquals("C_msg", posted.channelId)
            assertEquals("im_sdk_msg", posted.eventType)
            assertEquals("cli_1", posted.metadata["cmid"])
            assertEquals("c2s", posted.metadata["dir"])
            val decoded = ImEnvelopeCodec.decode(posted.text)!!
            assertEquals("cli_1", decoded.clientMessageId)
            assertEquals(EnvelopeDirection.C2S, decoded.direction)
            // The text is the sealed envelope JSON; the payload bytes must not be raw.
            assertTrue(posted.text.contains("\"sealed\":\""))
        }

    @Test
    fun `sending an s2c envelope is rejected`() =
        runTest {
            val transport = SlackTransport(config, credentials, FakeSlackApi(), backgroundScope)
            val result =
                transport.send(
                    c2sEnvelope("cli_1", byteArrayOf(1)).let { it.copyDirection(EnvelopeDirection.S2C) },
                )
            assertTrue(result is AppResult.Failure)
            assertTrue((result as AppResult.Failure).error is ImError.Protocol)
        }

    @Test
    fun `an envelope over the text cap is rejected before hitting slack`() =
        runTest {
            val api = FakeSlackApi()
            val small = SlackTransportConfig.Builder("C_msg", "C_ctl", "dev_a").setMaxTextLength(40).build()
            val transport = SlackTransport(small, credentials, api, backgroundScope)

            val result = transport.send(c2sEnvelope("cli_1", ByteArray(64)))
            assertTrue(result is AppResult.Failure)
            assertTrue((result as AppResult.Failure).error is ImError.ContentTooLarge)
            assertEquals(0, api.posts.size)
        }

    @Test
    fun `polling emits only this device's s2c envelopes`() =
        runTest {
            val api = FakeSlackApi()
            api.historyPages +=
                listOf(
                    slackMessage("1.1", ImEnvelopeCodec.encode(s2cEnvelope("srv_1", toDeviceId = "dev_a"))),
                    slackMessage("1.2", ImEnvelopeCodec.encode(s2cEnvelope("srv_2", toDeviceId = "dev_other"))),
                    slackMessage("1.3", ImEnvelopeCodec.encode(c2sEnvelope("mine", byteArrayOf(9)))),
                    SlackMessage.Builder("1.4").setText("human chatter").build(),
                )
            val pollScope = CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher(testScheduler))
            val transport = SlackTransport(config, credentials, api, pollScope)
            val received = mutableListOf<ImEnvelope>()
            // Subscribe before connecting: a replay-0 SharedFlow drops emissions that
            // have no collector yet.
            pollScope.launch { transport.incoming.collect { received += it } }

            transport.connect()
            assertEquals(ImTransportState.Connected, transport.state.value)
            transport.close()
            pollScope.cancel()

            assertEquals(listOf("srv_1"), received.map { it.clientMessageId })
        }

    @Test
    fun `control channel correlates nonce and expected op`() =
        runTest {
            val api = FakeSlackApi()
            val channel = SlackControlChannel(config.copyWithControlPoll(200L), api)
            val request =
                ImControlFrame
                    .Builder(ImControlOp.SessionRequest, "dev_a", "n1")
                    .setTs(10L)
                    .build()
            api.historyPages +=
                listOf(
                    slackMessage(
                        "2.1",
                        "{not a control frame}",
                    ),
                    slackMessage(
                        "2.2",
                        io.sanato.appkit.core.im.ImControlCodec.encode(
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
            // The request was posted to the *control* channel, never the message one.
            assertEquals("C_ctl", api.posts.single().channelId)
        }

    @Test
    fun `control timeout is a protocol error, not a hang`() =
        runTest {
            val api = FakeSlackApi()
            val channel = SlackControlChannel(config.copyWithControlPoll(200L), api)
            val result =
                channel.request(
                    ImControlFrame.Builder(ImControlOp.SessionRequest, "dev_a", "n1").build(),
                    timeoutMillis = 400L,
                )
            assertTrue(result is AppResult.Failure)
            assertEquals("CONTROL_TIMEOUT", (result as AppResult.Failure).error.let { (it as ImError.Protocol).code })
        }

    @Test
    fun `slack ts comparison does not lose precision`() {
        assertTrue("1733310000.123456".asSlackTs() > "1733310000.123455".asSlackTs())
        assertTrue("1733310000.2".asSlackTs() > "1733310000.199999".asSlackTs())
        assertEquals(0, "1733310000.10".asSlackTs().compareTo("1733310000.1".asSlackTs()))
    }

    @Test
    fun `credentials toString is redacted`() {
        val token = SlackCredentials.BotToken("xoxb-super-secret-value", "T1", "B1")
        assertTrue(!token.toString().contains("super-secret"))
        assertEquals("****", SlackCredentials.redact("abc"))
    }

    @Test
    fun `send checks history before retrying after ambiguous network failure to prevent duplicates`() =
        runTest {
            val api = FakeSlackApi()
            api.postResults += AppResult.Failure(ImError.Network(RuntimeException("timeout")))
            // Simulate Slack actually having persisted the timed-out message with matching cmid metadata.
            api.historyPages +=
                listOf(
                    SlackMessage
                        .Builder("10.000001")
                        .setText(ImEnvelopeCodec.encode(c2sEnvelope("cli_retry", byteArrayOf(1, 2, 3))))
                        .setMetadata(mapOf("cmid" to "cli_retry", "dir" to "c2s"))
                        .build(),
                )
            val transport = SlackTransport(config, credentials, api, backgroundScope)
            val env = c2sEnvelope("cli_retry", byteArrayOf(1, 2, 3))

            val first = transport.send(env)
            assertTrue(first is AppResult.Failure)

            val second = transport.send(env)
            assertTrue("retry should detect already-posted cmid and succeed", second is AppResult.Success)
            assertEquals("must not double-post to Slack", 0, api.posts.size)
        }

    @Test
    fun `poll recovers state back to Connected after transient failure`() =
        runTest {
            val api = FakeSlackApi()
            api.historyResults += AppResult.Failure(ImError.RateLimited(1_000L))
            api.historyResults += AppResult.Success(emptyList())
            val pollScope = CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher(testScheduler))
            val transport = SlackTransport(config, credentials, api, pollScope)

            transport.connect()
            assertTrue(transport.state.value is ImTransportState.Reconnecting)

            testScheduler.advanceTimeBy(1_500L)
            testScheduler.runCurrent()

            assertEquals(ImTransportState.Connected, transport.state.value)
            transport.close()
            pollScope.cancel()
        }

    @Test
    fun `control channel ignores spoofed matching-nonce frames rejected by accept predicate`() =
        runTest {
            val api = FakeSlackApi()
            val channel = SlackControlChannel(config.copyWithControlPoll(200L), api)
            val request = ImControlFrame.Builder(ImControlOp.SessionRequest, "dev_a", "n1").setTs(10L).build()
            api.historyPages +=
                listOf(
                    slackMessage(
                        "2.1",
                        io.sanato.appkit.core.im.ImControlCodec.encode(
                            ImControlFrame
                                .Builder(ImControlOp.SessionResponse, "attacker", "n1")
                                .setTargetDeviceId("dev_a")
                                .setBody(mapOf("sessionId" to "spoofed"))
                                .setSignature("bad")
                                .build(),
                        ),
                    ),
                    slackMessage(
                        "2.2",
                        io.sanato.appkit.core.im.ImControlCodec.encode(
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

    // ── fixtures ──────────────────────────────────────────────────────

    private fun c2sEnvelope(
        cmid: String,
        sealed: ByteArray,
    ): ImEnvelope =
        ImEnvelope
            .Builder("slack:T1:C_msg", cmid, sealed)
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
            .Builder("slack:T1:C_msg", cmid, byteArrayOf(4, 5, 6))
            .setDirection(EnvelopeDirection.S2C)
            .setId("msg_$cmid")
            .setFrom("srv", "")
            .setToDeviceId(toDeviceId)
            .setOrigin(ImOrigin.Server)
            .setClientSentAtMillis(1L)
            .setContentType("text")
            .build()

    private fun slackMessage(
        ts: String,
        envelopeJson: String,
    ): SlackMessage =
        SlackMessage
            .Builder(ts)
            .setText(envelopeJson)
            .build()
}

/** The few conveniences the tests need beyond the production API. */
private fun SlackTransportConfig.copyWithControlPoll(millis: Long): SlackTransportConfig =
    SlackTransportConfig
        .Builder(messageChannelId, controlChannelId, selfDeviceId)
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

internal class FakeSlackApi : SlackApi {
    class Post(
        val channelId: String,
        val text: String,
        val eventType: String,
        val metadata: Map<String, String>,
    )

    val posts = mutableListOf<Post>()
    val postResults = ArrayDeque<AppResult<String>>()
    val historyPages = ArrayDeque<List<SlackMessage>>()
    val historyResults = ArrayDeque<AppResult<List<SlackMessage>>>()

    override suspend fun postMessage(
        channelId: String,
        text: String,
        metadataEventType: String,
        metadata: Map<String, String>,
        threadTs: String?,
    ): AppResult<String> {
        postResults.removeFirstOrNull()?.let { return it }
        posts += Post(channelId, text, metadataEventType, metadata)
        return AppResult.Success("${posts.size}.000001")
    }

    override suspend fun history(
        channelId: String,
        oldestExclusive: String?,
        limit: Int,
    ): AppResult<List<SlackMessage>> =
        historyResults.removeFirstOrNull() ?: AppResult.Success(historyPages.removeFirstOrNull().orEmpty())

    override suspend fun authTest(): AppResult<SlackAuth> = AppResult.Success(SlackAuth.Builder("T1", "U1").build())
}
