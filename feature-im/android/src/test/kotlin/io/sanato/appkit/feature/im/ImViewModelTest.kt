package io.sanato.appkit.feature.im

import app.cash.turbine.test
import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImCapabilities
import io.sanato.appkit.core.im.ImChannel
import io.sanato.appkit.core.im.ImClient
import io.sanato.appkit.core.im.ImConnectionState
import io.sanato.appkit.core.im.ImContent
import io.sanato.appkit.core.im.ImConversation
import io.sanato.appkit.core.im.ImConversationQuery
import io.sanato.appkit.core.im.ImCursor
import io.sanato.appkit.core.im.ImDirection
import io.sanato.appkit.core.im.ImDraft
import io.sanato.appkit.core.im.ImEvent
import io.sanato.appkit.core.im.ImMessage
import io.sanato.appkit.core.im.ImMessagePreview
import io.sanato.appkit.core.im.ImPage
import io.sanato.appkit.core.im.ImSender
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ImViewModelTest {
    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun `conversations flow renders loading then content`() =
        runTest {
            val viewModel = ImViewModel(FakeImClient())

            viewModel.conversations().test {
                assertTrue(awaitItem().isLoading)
                assertEquals(1, awaitItem().data?.size)
                cancelAndIgnoreRemainingEvents()
            }
        }

    @Test
    fun `send trims the draft and queues one text message with a stable cmid`() =
        runTest {
            val client = FakeImClient()
            val viewModel = ImViewModel(client)

            viewModel.send("feishu:oc_1", "  hello  ", ImCapabilities.feishuBot())
            testScheduler.advanceUntilIdle()

            val draft = client.sent.single()
            assertEquals("feishu:oc_1", draft.conversationId)
            assertEquals("hello", (draft.content as ImContent.Text).text)
            assertTrue("cmid must be a ULID-shaped client id", draft.clientMessageId.startsWith("cli_"))
        }

    @Test
    fun `blank or oversized input is not queued`() =
        runTest {
            val client = FakeImClient()
            val viewModel = ImViewModel(client)
            val caps = ImCapabilities.slackTransport()

            viewModel.send("feishu:oc_1", "   ", caps)
            viewModel.send("feishu:oc_1", "x".repeat(caps.maxTextLength + 1), caps)
            testScheduler.advanceUntilIdle()

            assertEquals(0, client.sent.size)
        }

    @Test
    fun `retry reuses the existing clientMessageId and never mints a new one`() =
        runTest {
            val client = FakeImClient()
            val viewModel = ImViewModel(client)

            viewModel.retry("cli_existing")
            testScheduler.advanceUntilIdle()

            assertEquals(listOf("cli_existing"), client.retried)
            assertEquals(0, client.sent.size)
        }

    @Test
    fun `canSend is the single gate used by composer and submit`() {
        val caps = ImCapabilities.slackTransport()
        assertFalse(ImViewModel.canSend("", caps))
        assertFalse(ImViewModel.canSend("   ", caps))
        assertTrue(ImViewModel.canSend("hi", caps))
        assertFalse(ImViewModel.canSend("x".repeat(caps.maxTextLength + 1), caps))
        assertTrue(ImViewModel.canSend("x".repeat(caps.maxTextLength), caps))
    }
}

/**
 * Minimal [ImClient] stub: records sends/retries and emits one conversation.
 * The engine's outbox semantics have their own tests; this one only proves the
 * reference UI wires the same `clientMessageId` through retry and gates on
 * capabilities, not on a provider name.
 */
private class FakeImClient : ImClient {
    val sent = mutableListOf<ImDraft>()
    val retried = mutableListOf<String>()

    private val capabilities = ImCapabilities.feishuBot()
    private val sender = ImSender.Builder("owner").setDeviceId("dev_a").build()
    private val message =
        ImMessage
            .Builder(
                id = "msg_1",
                clientMessageId = "cli_1",
                conversationId = "feishu:oc_1",
                sender = sender,
                content = ImContent.Text("hi"),
            ).setDirection(ImDirection.Outgoing)
            .setSentAtMillis(1_733_310_000_000L)
            .build()

    private val conversation =
        ImConversation
            .Builder(
                id = "feishu:oc_1",
                channelId = "ch_im",
                capabilities = capabilities,
            ).setTitle("Owner")
            .setLastMessage(
                ImMessagePreview
                    .Builder("msg_1", "owner", "hi", 1_733_310_000_000L)
                    .build(),
            ).setUnreadCount(1)
            .setLastSeq(1L)
            .setUpdatedAtMillis(1_733_310_000_000L)
            .build()

    override val connection: StateFlow<ImConnectionState> =
        MutableStateFlow<ImConnectionState>(ImConnectionState.Connected(sessionId = "sess_1")).asStateFlow()

    override val events: SharedFlow<ImEvent> = MutableSharedFlow<ImEvent>().asSharedFlow()

    override val channels: StateFlow<List<ImChannel>> = MutableStateFlow(emptyList<ImChannel>()).asStateFlow()

    override fun conversations(query: ImConversationQuery): Flow<List<ImConversation>> =
        MutableStateFlow(listOf(conversation))

    override fun messages(
        conversationId: String,
        limit: Int,
    ): Flow<List<ImMessage>> = MutableStateFlow(listOf(message))

    override suspend fun history(
        conversationId: String,
        before: ImCursor?,
        limit: Int,
    ): AppResult<ImPage<ImMessage>> = AppResult.Success(ImPage.of(listOf(message)))

    override suspend fun send(draft: ImDraft): AppResult<ImMessage> {
        sent += draft
        return AppResult.Success(message)
    }

    override suspend fun retry(clientMessageId: String): AppResult<ImMessage> {
        retried += clientMessageId
        return AppResult.Success(message)
    }

    override suspend fun markRead(
        conversationId: String,
        upToSeq: Long,
    ): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun setTyping(
        conversationId: String,
        typing: Boolean,
    ) = Unit

    override suspend fun update(
        messageId: String,
        content: ImContent,
    ): AppResult<ImMessage> = AppResult.Success(message)

    override suspend fun delete(messageId: String): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun connect(): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun resync() = Unit

    override fun close() = Unit
}
