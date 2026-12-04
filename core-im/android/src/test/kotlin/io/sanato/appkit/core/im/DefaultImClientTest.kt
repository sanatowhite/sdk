package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.crypto.Ime1Direction
import io.sanato.appkit.core.im.crypto.Ime1Routing
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class DefaultImClientTest {
    private fun build(
        scope: TestScope,
        transport: FakeImTransport,
        store: ImStore = InMemoryImStore(),
        context: ImClientContext = testContext(),
        session: ImSession = testKeys(context.deviceId),
    ): DefaultImClient {
        val provider = MutableImSessionProvider({ AppResult.Success(session) })
        return DefaultImClient(
            context = context,
            transport = transport,
            store = store,
            sealer = Ime1Sealer(),
            sessions = provider,
            scope = scope.backgroundScope,
            ioDispatcher = UnconfinedTestDispatcher(scope.testScheduler),
            clock = { 1_733_310_000_123L },
        )
    }

    /**
     * Runs the engine's workers. `advanceUntilIdle()` alone does not advance
     * virtual time for coroutines started on `backgroundScope`, so retry delays
     * need an explicit `advanceTimeBy`.
     */
    private fun TestScope.flush() {
        advanceUntilIdle()
        advanceTimeBy(10 * 60 * 1000L)
        runCurrent()
    }

    @Test
    fun `send seals an envelope and advances the optimistic row to Sent`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            val draft = draft("hello")
            val accepted = client.send(draft)
            assertTrue(accepted is AppResult.Success)
            assertEquals(ImDeliveryStatus.Sending, (accepted as AppResult.Success).data.status)

            flush()

            assertEquals(1, transport.sent.size)
            val envelope = transport.sent.single()
            assertEquals(EnvelopeDirection.C2S, envelope.direction)
            assertEquals(draft.clientMessageId, envelope.clientMessageId)
            assertEquals("slack:test:ch", envelope.conversationId)
            assertTrue(envelope.sealed.isNotEmpty())

            val stored = store.messageByClientId(draft.clientMessageId)
            assertNotNull(stored)
            assertEquals(ImDeliveryStatus.Sent, stored!!.status)
            assertEquals(emptyList<Any>(), store.pendingOutbox(10))
            // Regression: markSent must replace the optimistic row instead of
            // leaving a zombie Sending duplicate with another local id.
            assertEquals(1, store.messages("slack:test:ch", null, 10).size)
        }

    @Test
    fun `retryable failure backs off then reuses the same clientMessageId`() =
        runTest {
            val transport = FakeImTransport()
            transport.sendResults += AppResult.Failure(ImError.Network(RuntimeException("boom")))
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            val draft = draft("hello")
            client.send(draft)
            flush()

            assertEquals(1, transport.sent.size)
            assertEquals(draft.clientMessageId, transport.sent.single().clientMessageId)
            assertEquals(ImDeliveryStatus.Sent, store.messageByClientId(draft.clientMessageId)!!.status)
        }

    @Test
    fun `fatal failure is not auto-retried and stays Failed`() =
        runTest {
            val transport = FakeImTransport()
            transport.sendResults +=
                AppResult.Failure(ImError.ChannelUnavailable("ch_slack_1", "channel_not_found"))
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            val draft = draft("hello")
            client.send(draft)
            flush()

            assertEquals(0, transport.sent.size)
            assertEquals(ImDeliveryStatus.Failed, store.messageByClientId(draft.clientMessageId)!!.status)
            assertEquals(1, store.failedOutbox().size)

            // The user retries explicitly: same cmid, same payload, now accepted.
            client.retry(draft.clientMessageId)
            flush()
            assertEquals(1, transport.sent.size)
            assertEquals(draft.clientMessageId, transport.sent.single().clientMessageId)
        }

    @Test
    fun `incoming envelope is decrypted stored and acked`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            transport.emit(serverEnvelope(syncSeq = 1, seq = 10, text = "reply"))
            flush()

            val messages = store.messages("slack:test:ch", null, 10)
            assertEquals(1, messages.size)
            assertEquals("reply", (messages.single().content as ImContent.Text).text)
            assertEquals(ImDirection.Incoming, messages.single().direction)
            assertEquals(listOf("slack:test:ch" to 1L), transport.acked)
        }

    @Test
    fun `duplicate syncSeq is stored once`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            val envelope = serverEnvelope(syncSeq = 1, seq = 10, text = "reply")
            transport.emit(envelope)
            flush()
            transport.emit(envelope)
            flush()

            assertEquals(1, store.messages("slack:test:ch", null, 10).size)
            assertEquals(1, transport.acked.size)
        }

    @Test
    fun `a syncSeq gap is stored, never acked past, and coalesces once filled`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            transport.emit(serverEnvelope(syncSeq = 2, seq = 12, text = "second"))
            flush()
            assertEquals(0, transport.acked.size)

            transport.emit(serverEnvelope(syncSeq = 1, seq = 11, text = "first"))
            flush()

            assertEquals(2, store.messages("slack:test:ch", null, 10).size)
            // Once 1 fills the hole, buffered 2 coalesces and advances watermark to 2.
            assertEquals(listOf("slack:test:ch" to 2L), transport.acked)
        }

    @Test
    fun `own echo and foreign to_did are ignored`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val context = testContext(deviceId = "dev_a")
            val client = build(this, transport, store, context)
            client.connect()
            flush()

            transport.emit(
                serverEnvelope(
                    syncSeq = 1,
                    seq = 10,
                    text = "echo",
                    fromDeviceId = "dev_a",
                    fromServer = false,
                ),
            )
            transport.emit(serverEnvelope(syncSeq = 2, seq = 11, text = "foreign", toDeviceId = "dev_other"))
            flush()

            assertEquals(0, store.messages("slack:test:ch", null, 10).size)
            assertEquals(0, transport.acked.size)
        }

    @Test
    fun `text over the channel cap is rejected before queuing`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val shortChannel = testChannel(maxTextLength = 5)
            val client = build(this, transport, store, testContext(channel = shortChannel))
            client.connect()
            flush()

            val result = client.send(draft("far too long"))
            assertTrue(result is AppResult.Failure)
            assertTrue((result as AppResult.Failure).error is ImError.ContentTooLarge)
            assertEquals(0, store.pendingOutbox(10).size)
        }

    @Test
    fun `typing is a documented no-op and never throws`() =
        runTest {
            val client = build(this, FakeImTransport())
            client.connect()
            client.setTyping("slack:test:ch", true)
        }

    @Test
    fun `conversations and messages flows reflect the store`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            transport.emit(serverEnvelope(syncSeq = 1, seq = 10, text = "reply"))
            flush()

            val conversations = client.conversations().first()
            assertEquals(1, conversations.size)
            assertEquals("slack:test:ch", conversations.single().id)
            assertEquals("reply", conversations.single().lastMessage!!.preview)

            val messages = client.messages("slack:test:ch").first()
            assertEquals(1, messages.size)
        }

    @Test
    fun `history pages backwards by seq`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()
            repeat(3) { index ->
                transport.emit(
                    serverEnvelope(
                        syncSeq = (index + 1).toLong(),
                        seq = (index + 10).toLong(),
                        text = "m$index",
                    ),
                )
            }
            flush()

            val firstPage =
                client.history("slack:test:ch", limit = 2).let { (it as AppResult.Success).data }
            assertEquals(listOf(12L, 11L), firstPage.items.map { it.seq })
            assertEquals("11", firstPage.next!!.value)

            val secondPage =
                client
                    .history("slack:test:ch", before = firstPage.next, limit = 2)
                    .let { (it as AppResult.Success).data }
            assertEquals(listOf(10L), secondPage.items.map { it.seq })
        }

    @Test
    fun `session expired triggers one forced refresh and resends the draft`() =
        runTest {
            val transport = FakeImTransport()
            transport.sendResults += AppResult.Failure(ImError.SessionExpired("sess_old"))
            val store = InMemoryImStore()
            var refreshes = 0
            val provider =
                MutableImSessionProvider({ force ->
                    if (force) refreshes++
                    AppResult.Success(testKeys("dev_a", dskId = if (force) 2 else 1))
                })
            val client =
                DefaultImClient(
                    context = testContext(),
                    transport = transport,
                    store = store,
                    sealer = Ime1Sealer(),
                    sessions = provider,
                    scope = backgroundScope,
                    ioDispatcher = UnconfinedTestDispatcher(testScheduler),
                    clock = { 1_733_310_000_123L },
                )
            client.connect()
            flush()

            val draft = draft("after expiry")
            client.send(draft)
            flush()

            assertEquals(1, refreshes)
            assertEquals(1, transport.sent.size)
            assertEquals(ImDeliveryStatus.Sent, store.messageByClientId(draft.clientMessageId)!!.status)
        }

    @Test
    fun `incoming edit and delete mutate target message in place without bumping unread`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val client = build(this, transport, store)
            client.connect()
            flush()

            transport.emit(serverEnvelope(syncSeq = 1, seq = 10, text = "original"))
            flush()
            assertEquals(1, store.conversation("slack:test:ch")!!.unreadCount)

            val editRouting =
                Ime1Routing
                    .Builder("slack:test:ch", "srv_edit_10", "srv", 1_733_310_000_500L)
                    .setOrigin(true)
                    .setEditTargetMessageId("msg_10")
                    .setEditVersion(1)
                    .build()
            val editSealed =
                Ime1Sealer().seal(
                    "edited".toByteArray(),
                    editRouting,
                    testKeys("dev_a"),
                    Ime1Direction.S2C,
                )
            transport.emit(
                ImEnvelope
                    .Builder("slack:test:ch", "srv_edit_10", editSealed)
                    .setDirection(EnvelopeDirection.S2C)
                    .setId("evt_edit_10")
                    .setFrom("srv", "")
                    .setToDeviceId("dev_a")
                    .setOrigin(ImOrigin.Server)
                    .setSeq(10)
                    .setSyncSeq(2)
                    .setClientSentAtMillis(1_733_310_000_500L)
                    .setServerTs(1_733_310_000_900L)
                    .setContentType("text")
                    .setEditTargetId("msg_10")
                    .setEditVersion(1)
                    .build(),
            )
            flush()

            val messagesAfterEdit = store.messages("slack:test:ch", null, 10)
            assertEquals(1, messagesAfterEdit.size)
            assertEquals("edited", (messagesAfterEdit.single().content as ImContent.Text).text)
            assertEquals(1, messagesAfterEdit.single().editVersion)
            assertEquals(1, store.conversation("slack:test:ch")!!.unreadCount)

            val deletePayload = ImContentCodec.encode(ImContent.System("message.deleted", "msg_10")).second
            val deleteRouting =
                Ime1Routing
                    .Builder("slack:test:ch", "srv_del_10", "srv", 1_733_310_000_600L)
                    .setOrigin(true)
                    .setContentType(io.sanato.appkit.core.im.crypto.Ime1ContentType.SYSTEM)
                    .setEditTargetMessageId("msg_10")
                    .setEditVersion(2)
                    .build()
            val deleteSealed = Ime1Sealer().seal(deletePayload, deleteRouting, testKeys("dev_a"), Ime1Direction.S2C)
            transport.emit(
                ImEnvelope
                    .Builder("slack:test:ch", "srv_del_10", deleteSealed)
                    .setDirection(EnvelopeDirection.S2C)
                    .setId("evt_del_10")
                    .setFrom("srv", "")
                    .setToDeviceId("dev_a")
                    .setOrigin(ImOrigin.Server)
                    .setSeq(10)
                    .setSyncSeq(3)
                    .setClientSentAtMillis(1_733_310_000_600L)
                    .setServerTs(1_733_310_001_000L)
                    .setContentType("system")
                    .setEditTargetId("msg_10")
                    .setEditVersion(2)
                    .build(),
            )
            flush()

            val messagesAfterDelete = store.messages("slack:test:ch", null, 10)
            assertEquals(1, messagesAfterDelete.size)
            assertTrue(messagesAfterDelete.single().isDeleted)
            assertEquals(1, store.conversation("slack:test:ch")!!.unreadCount)
        }

    @Test
    fun `multibyte utf8 text exceeding byte cap is rejected before queuing`() =
        runTest {
            val transport = FakeImTransport()
            val store = InMemoryImStore()
            val shortChannel = testChannel(maxTextLength = 5)
            val client = build(this, transport, store, testContext(channel = shortChannel))
            client.connect()
            flush()

            // Two Chinese characters are 6 UTF-8 bytes even though String.length == 2.
            val result = client.send(draft("你好"))
            assertTrue(result is AppResult.Failure)
            assertTrue((result as AppResult.Failure).error is ImError.ContentTooLarge)
            assertEquals(0, store.pendingOutbox(10).size)
        }

    @Test
    fun `envelope codec omits null keys, enforces v1, and rejects mid-stream base64 padding`() {
        val env =
            ImEnvelope
                .Builder("fb:owner:main", "cli_1", byteArrayOf(1, 2, 3))
                .setDirection(EnvelopeDirection.C2S)
                .setFrom("owner", "dev_a")
                .setClientSentAtMillis(100L)
                .build()
        val encoded = ImEnvelopeCodec.encode(env)
        assertTrue("null keys waste Slack budget: $encoded", !encoded.contains("null"))
        assertNotNull(ImEnvelopeCodec.decode(encoded))
        assertEquals(null, ImEnvelopeCodec.decode(encoded.replace("\"v\":1", "\"v\":2")))
        assertEquals(null, ImBase64.decode("AA==AAAA"))
    }

    @Test
    fun `content codec round-trips unsupported, location, and system without misdecoding`() {
        val unsupported = ImContent.Unsupported("slack.blocks", "{\"x\":1}")
        val (uType, uBytes) = ImContentCodec.encode(unsupported)
        assertEquals(unsupported, ImContentCodec.decode(uType, uBytes))

        val loc = ImContent.Location(37.7749, -122.4194, "SF")
        val (lType, lBytes) = ImContentCodec.encode(loc)
        assertEquals(loc, ImContentCodec.decode(lType, lBytes))

        val sys = ImContent.System("member.joined", "Alice")
        val (sType, sBytes) = ImContentCodec.encode(sys)
        assertEquals(sys, ImContentCodec.decode(sType, sBytes))

        // Unknown JSON object under SYSTEM must decode as Unsupported, never Location(0, 0).
        val unknown =
            ImContentCodec.decode(
                io.sanato.appkit.core.im.crypto.Ime1ContentType.SYSTEM,
                "{\"foo\":1}".toByteArray(),
            )
        assertTrue(unknown is ImContent.Unsupported)
    }

    private fun draft(text: String): ImDraft =
        ImDraft
            .Builder(
                clientMessageId = "cli_01JTEST",
                conversationId = "slack:test:ch",
                content = ImContent.Text(text),
                sentAtMillis = 1_733_310_000_123L,
            ).build()

    private fun serverEnvelope(
        syncSeq: Long,
        seq: Long,
        text: String,
        fromDeviceId: String = "",
        toDeviceId: String = "dev_a",
        fromServer: Boolean = true,
    ): ImEnvelope {
        val session = testKeys("dev_a")
        val routing =
            Ime1Routing
                .Builder(
                    conversationId = "slack:test:ch",
                    clientMessageId = "srv_$seq",
                    senderUserId = "srv",
                    clientSentAtMillis = 1_733_310_000_456L,
                ).setSenderDeviceId(fromDeviceId)
                .setOrigin(fromServer)
                .build()
        val sealed = Ime1Sealer().seal(text.toByteArray(), routing, session, Ime1Direction.S2C)
        return ImEnvelope
            .Builder("slack:test:ch", "srv_$seq", sealed)
            .setDirection(EnvelopeDirection.S2C)
            .setId("msg_$seq")
            .setFrom("srv", fromDeviceId)
            .setToDeviceId(toDeviceId)
            .setOrigin(if (fromServer) ImOrigin.Server else ImOrigin.Client)
            .setSeq(seq)
            .setSyncSeq(syncSeq)
            .setClientSentAtMillis(1_733_310_000_456L)
            .setServerTs(1_733_310_000_789L)
            .setContentType("text")
            .build()
    }
}
