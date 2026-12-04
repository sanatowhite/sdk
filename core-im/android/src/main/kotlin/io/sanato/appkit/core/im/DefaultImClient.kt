package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.crypto.Ime1ContentType
import io.sanato.appkit.core.im.crypto.Ime1Direction
import io.sanato.appkit.core.im.crypto.Ime1Routing
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean

/**
 * The v1 engine: optimistic outbox, inbound demux, dedupe, contiguous-sync
 * watermark.
 *
 * These behaviours are reviewed decisions, not accidents
 * (docs/im-sdk-architecture.md §4.5, §6.7):
 *
 * 1. **`send()` means "queued locally"**, never "delivered". The optimistic row
 *    is stored as [ImDeliveryStatus.Sending]; carrier acceptance and the
 *    server's `s2c` echo advance it.
 * 2. **One serial outbox**, and `clientMessageId` is never regenerated on retry
 *    — that is the one thing that reliably produces duplicates.
 * 3. **`messageSeq` != `syncSeq`.** [ImMessage.seq] is the server's per-message
 *    number; the event-stream `syncSeq` drives gap detection and acks, so an
 *    offline device still receives edits and deletes (review F2).
 * 4. **Only a contiguous watermark is acked.** A hole stops the ack, because
 *    acking past it lets the server GC the missing event forever (§4.5).
 * 5. **Inbound bodies never go through [events]** (transport → decrypt → store).
 *    [events] carries transient signals only, so a slow UI cannot drop a message
 *    (§4.6).
 */
public class DefaultImClient(
    private val context: ImClientContext,
    private val transport: ImTransport,
    private val store: ImStore,
    private val sealer: ImSealer,
    private val sessions: ImSessionProvider,
    private val scope: CoroutineScope,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val clock: () -> Long = System::currentTimeMillis,
    private val logger: ImLogger = ImLogger.None,
    private val retryPolicy: ImRetryPolicy = ImRetryPolicy.default(),
) : ImClient {
    private val job = SupervisorJob(scope.coroutineContext[Job])
    private val workerScope = CoroutineScope(scope.coroutineContext + job + ioDispatcher)

    private val connectionState = MutableStateFlow<ImConnectionState>(ImConnectionState.Connecting)
    private val eventFlow =
        MutableSharedFlow<ImEvent>(replay = 0, extraBufferCapacity = 64, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    private val channelsState = MutableStateFlow(listOf(context.channel))
    private val conversationsState = MutableStateFlow<List<ImConversation>>(emptyList())
    private val messagesState = MutableStateFlow<Map<String, List<ImMessage>>>(emptyMap())

    private val outboxSignal = Channel<Unit>(Channel.CONFLATED)
    private val started = AtomicBoolean(false)

    override val connection: StateFlow<ImConnectionState> = connectionState.asStateFlow()

    override val events: SharedFlow<ImEvent> = eventFlow.asSharedFlow()

    override val channels: StateFlow<List<ImChannel>> = channelsState.asStateFlow()

    override fun conversations(query: ImConversationQuery): Flow<List<ImConversation>> =
        conversationsState.map { list ->
            list
                .asSequence()
                .filter { query.channelId == null || it.channelId == query.channelId }
                .take(query.limit)
                .toList()
        }

    override fun messages(
        conversationId: String,
        limit: Int,
    ): Flow<List<ImMessage>> = messagesState.map { it[conversationId]?.take(limit).orEmpty() }

    override suspend fun history(
        conversationId: String,
        before: ImCursor?,
        limit: Int,
    ): AppResult<ImPage<ImMessage>> {
        val page = store.messages(conversationId, before?.value?.toLongOrNull(), limit)
        val next =
            page.lastOrNull()?.takeIf { it.seq > 0 && page.size == limit }?.let { ImCursor.of(it.seq.toString()) }
        return AppResult.Success(ImPage.of(page, next))
    }

    override suspend fun send(draft: ImDraft): AppResult<ImMessage> {
        validate(draft)?.let { return it }
        store.enqueue(draft)
        val optimistic = optimistic(draft, ImDeliveryStatus.Sending)
        store.upsertMessages(listOf(optimistic))
        // The conversation row must exist before the server echoes anything back,
        // otherwise the first outgoing message shows up in no conversation.
        touchConversation(optimistic)
        reload(draft.conversationId)
        outboxSignal.trySend(Unit)
        return AppResult.Success(optimistic)
    }

    override suspend fun retry(clientMessageId: String): AppResult<ImMessage> {
        val draft =
            store.failedOutbox().firstOrNull { it.first.clientMessageId == clientMessageId }?.first
                ?: return AppResult.Failure(ImError.NotFound("failed draft $clientMessageId"))
        return send(draft)
    }

    override suspend fun markRead(
        conversationId: String,
        upToSeq: Long,
    ): AppResult<Unit> {
        val existing =
            store.conversation(conversationId)
                ?: return AppResult.Failure(ImError.NotFound("conversation $conversationId"))
        store.upsertConversations(
            listOf(
                ImConversation
                    .Builder(existing.id, existing.channelId, existing.capabilities)
                    .setKind(existing.kind)
                    .setTitle(existing.title)
                    .setParticipantIds(existing.participantIds)
                    .setLastMessage(existing.lastMessage)
                    .setUnreadCount(0)
                    .setLastSeq(maxOf(existing.lastSeq, upToSeq))
                    .setUpdatedAtMillis(existing.updatedAtMillis)
                    .build(),
            ),
        )
        refreshConversations()
        return AppResult.Success(Unit)
    }

    override suspend fun setTyping(
        conversationId: String,
        typing: Boolean,
    ) {
        // Slack bots have no typing indicator and the v1 SPI carries no frame for
        // it, so this is a documented no-op rather than a failure — the UI can call
        // it unconditionally and Phase 3 turns it into a real control frame.
        if (context.channel.capabilities.supportsTypingIndicator) {
            logger.info("im_typing_not_implemented")
        }
    }

    override suspend fun update(
        messageId: String,
        content: ImContent,
    ): AppResult<ImMessage> {
        val existing =
            store.messageById(messageId)
                ?: return AppResult.Failure(ImError.NotFound("message $messageId"))
        val draft =
            ImDraft
                .Builder(
                    clientMessageId = ImIds.clientMessageId(clock()),
                    conversationId = existing.conversationId,
                    content = content,
                    sentAtMillis = clock(),
                ).setEditTarget(existing.id, existing.editVersion + 1)
                .build()
        return send(draft)
    }

    override suspend fun delete(messageId: String): AppResult<Unit> {
        val existing =
            store.messageById(messageId)
                ?: return AppResult.Failure(ImError.NotFound("message $messageId"))
        val draft =
            ImDraft
                .Builder(
                    clientMessageId = ImIds.clientMessageId(clock()),
                    conversationId = existing.conversationId,
                    content = ImContent.System(code = DELETE_EVENT, text = existing.id),
                    sentAtMillis = clock(),
                ).setEditTarget(existing.id, existing.editVersion + 1)
                .build()
        return when (val result = send(draft)) {
            is AppResult.Success -> AppResult.Success(Unit)
            is AppResult.Failure -> result
        }
    }

    override suspend fun connect(): AppResult<Unit> {
        val session =
            when (val result = sessions.session()) {
                is AppResult.Success -> {
                    result.data
                }

                is AppResult.Failure -> {
                    connectionState.value = ImConnectionState.Failed(result.error.asImError())
                    return result
                }
            }
        ensureWorkers()
        transport.connect()
        reloadAll()
        connectionState.value = ImConnectionState.Connected(session.sessionId)
        return AppResult.Success(Unit)
    }

    override suspend fun resync() {
        transport.close()
        transport.connect()
        reloadAll()
    }

    override fun close() {
        // Non-suspending on purpose: sign-out must not block the main thread, and
        // the transport teardown needs a scope that outlives this call.
        job.cancel()
        scope.launch(ioDispatcher) { transport.close() }
    }

    // ── workers ───────────────────────────────────────────────────────

    private fun ensureWorkers() {
        println("DBG ensureWorkers called, started=${started.get()}")
        if (!started.compareAndSet(false, true)) return
        workerScope.launch { observeTransportState() }
        workerScope.launch { receiveLoop() }
        workerScope.launch { outboxLoop() }
        println("DBG launched job=${job.isActive} scopeActive=${workerScope.isActive}")
    }

    private suspend fun observeTransportState() {
        transport.state.collect { state ->
            connectionState.value =
                when (state) {
                    ImTransportState.Idle, ImTransportState.Connecting -> {
                        ImConnectionState.Connecting
                    }

                    ImTransportState.Connected -> {
                        when (val session = sessions.session()) {
                            is AppResult.Success -> ImConnectionState.Connected(session.data.sessionId)
                            is AppResult.Failure -> ImConnectionState.Connecting
                        }
                    }

                    is ImTransportState.Reconnecting -> {
                        ImConnectionState.Reconnecting(state.attempt, state.delayMillis)
                    }

                    is ImTransportState.Failed -> {
                        ImConnectionState.Failed(state.error)
                    }
                }
        }
    }

    private suspend fun receiveLoop() {
        transport.incoming.collect { envelope ->
            try {
                handle(envelope)
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Throwable) {
                logger.error("im_receive_failed")
                emit(ImEvent.Warning(ImError.Unknown(e)))
            }
        }
    }

    private suspend fun handle(envelope: ImEnvelope) {
        // Anti-loop rules (§7.3.3.3): in the shared-bot Slack pipeline `bot_id` is
        // useless, so direction + addressing + own-device id is the whole filter.
        if (envelope.direction != EnvelopeDirection.S2C) return
        if (envelope.toDeviceId.isNotEmpty() && envelope.toDeviceId != context.deviceId) return
        if (envelope.fromDeviceId.isNotEmpty() && envelope.fromDeviceId == context.deviceId) return

        val session =
            when (val result = sessions.session()) {
                is AppResult.Success -> {
                    result.data
                }

                is AppResult.Failure -> {
                    emit(ImEvent.Warning(result.error.asImError()))
                    return
                }
            }

        val type = Ime1ContentType.fromWireName(envelope.contentType) ?: Ime1ContentType.SYSTEM
        val routing =
            Ime1Routing
                .Builder(
                    conversationId = envelope.conversationId,
                    clientMessageId = envelope.clientMessageId,
                    senderUserId = envelope.fromUserId.ifEmpty { SERVER_USER_ID },
                    clientSentAtMillis = envelope.clientSentAtMillis,
                ).setSenderDeviceId(envelope.fromDeviceId)
                .setContentType(type)
                .setOrigin(envelope.origin == ImOrigin.Server)
                .setReplyToMessageId(envelope.replyTo)
                .setThreadId(envelope.threadId)
                .setEditTargetMessageId(envelope.editTargetId)
                .setEditVersion(envelope.editVersion)
                .setAttachmentManifestHash(envelope.attachmentManifestHash)
                .build()

        val plaintext =
            try {
                sealer.open(envelope.sealed, routing, session, Ime1Direction.S2C)
            } catch (e: ImError) {
                logger.error("im_decrypt_failed", mapOf("cid" to envelope.conversationId))
                emit(ImEvent.Warning(e))
                return
            }

        val content = ImContentCodec.decode(type, plaintext)
        val isDelete = content is ImContent.System && content.code == DELETE_EVENT
        val existing = store.messageByClientId(envelope.clientMessageId)
        val message =
            ImMessage
                .Builder(
                    id = envelope.id ?: existing?.id ?: ImIds.localMessageId(clock()),
                    clientMessageId = envelope.clientMessageId,
                    conversationId = envelope.conversationId,
                    sender =
                        ImSender
                            .Builder(envelope.fromUserId.ifEmpty { SERVER_USER_ID })
                            .setDeviceId(envelope.fromDeviceId.ifEmpty { null })
                            .setExternal(envelope.origin == ImOrigin.Server)
                            .build(),
                    content = content,
                ).setSeq(envelope.seq)
                .setDirection(ImDirection.Incoming)
                .setStatus(ImDeliveryStatus.Sent)
                .setSentAtMillis(
                    if (envelope.clientSentAtMillis >
                        0
                    ) {
                        envelope.clientSentAtMillis
                    } else {
                        envelope.serverTs
                    },
                ).setEditedAtMillis(if (envelope.editTargetId != null && !isDelete) envelope.serverTs else null)
                .setDeletedAtMillis(if (isDelete) envelope.serverTs else null)
                .setReplyTo(envelope.replyTo)
                .setThreadId(envelope.threadId)
                .setEditVersion(envelope.editVersion)
                .setChannelRef(
                    ImChannelRef
                        .Builder(context.channel.id, envelope.conversationId)
                        .setExternalMessageId(envelope.id)
                        .setExternalThreadId(envelope.threadId)
                        .build(),
                ).build()

        store.upsertMessages(listOf(message))
        touchConversation(message)
        reload(message.conversationId)
        emit(if (existing == null) ImEvent.MessageReceived(message) else ImEvent.MessageUpdated(message))
        advanceWatermark(message.conversationId, envelope.syncSeq)
    }

    private suspend fun advanceWatermark(
        conversationId: String,
        syncSeq: Long,
    ) {
        if (syncSeq <= 0) return
        val current = store.contiguousSyncSeq(conversationId)
        if (syncSeq <= current) return
        if (syncSeq == current + 1) {
            store.setContiguousSyncSeq(conversationId, syncSeq)
            transport.ack(conversationId, syncSeq)
            return
        }
        emit(ImEvent.GapDetected(conversationId, current + 1, syncSeq))
    }

    private suspend fun outboxLoop() {
        println("DBG outboxLoop started active=${workerScope.isActive}")
        while (workerScope.isActive) {
            val drafts = store.pendingOutbox(OUTBOX_BATCH)
            println("DBG outbox drafts=${drafts.size}")
            if (drafts.isEmpty()) {
                outboxSignal.receive()
                continue
            }
            drafts.forEach { draft -> deliver(draft) }
        }
    }

    private suspend fun deliver(draft: ImDraft) {
        var attempt = 1
        while (workerScope.isActive) {
            store.markSending(draft.clientMessageId)
            when (val result = sealAndSend(draft)) {
                is AppResult.Success -> {
                    store.markSent(draft.clientMessageId, optimistic(draft, ImDeliveryStatus.Sent))
                    reload(draft.conversationId)
                    logger.info("im_send_sent", mapOf("cid" to draft.conversationId))
                    return
                }

                is AppResult.Failure -> {
                    val error = result.error.asImError()
                    val retryable = error.retryable && attempt < retryPolicy.maxAttempts
                    if (retryable) {
                        delay(retryPolicy.delayFor(attempt))
                        attempt++
                        if (error is ImError.SessionExpired) sessions.session(forceRefresh = true)
                        continue
                    }
                    store.markFailed(draft.clientMessageId, error)
                    store.upsertMessages(listOf(optimistic(draft, ImDeliveryStatus.Failed)))
                    reload(draft.conversationId)
                    logger.warn(
                        "im_send_failed",
                        mapOf("cid" to draft.conversationId, "code" to error.codeName),
                    )
                    emit(ImEvent.Warning(error))
                    return
                }
            }
        }
    }

    private suspend fun sealAndSend(draft: ImDraft): AppResult<Unit> {
        val session =
            when (val result = sessions.session()) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> return result
            }
        val (type, plaintext) = ImContentCodec.encode(draft.content)
        val routing =
            Ime1Routing
                .Builder(
                    conversationId = draft.conversationId,
                    clientMessageId = draft.clientMessageId,
                    senderUserId = context.userId,
                    clientSentAtMillis = draft.sentAtMillis,
                ).setSenderDeviceId(context.deviceId)
                .setContentType(type)
                .setOrigin(false)
                .setReplyToMessageId(draft.replyTo)
                .setThreadId(draft.threadId)
                .setEditTargetMessageId(draft.editTargetMessageId)
                .setEditVersion(draft.editVersion)
                .build()
        val sealed =
            try {
                sealer.seal(plaintext, routing, session, Ime1Direction.C2S)
            } catch (e: ImError) {
                return AppResult.Failure(e)
            }
        val envelope =
            ImEnvelope
                .Builder(
                    conversationId = draft.conversationId,
                    clientMessageId = draft.clientMessageId,
                    sealed = sealed,
                ).setDirection(EnvelopeDirection.C2S)
                .setFrom(context.userId, context.deviceId)
                .setOrigin(ImOrigin.Client)
                .setClientSentAtMillis(draft.sentAtMillis)
                .setContentType(type.wireName)
                .setReplyTo(draft.replyTo)
                .setThreadId(draft.threadId)
                .setEditTargetId(draft.editTargetMessageId)
                .setEditVersion(draft.editVersion)
                .build()
        return transport.send(envelope)
    }

    // ── state helpers ─────────────────────────────────────────────────

    private suspend fun reloadAll() {
        refreshConversations()
        store.conversations().forEach { refreshMessages(it.id) }
    }

    private suspend fun reload(conversationId: String) {
        refreshConversations()
        refreshMessages(conversationId)
    }

    private suspend fun refreshConversations() {
        conversationsState.value = store.conversations()
    }

    private suspend fun refreshMessages(conversationId: String) {
        val items = store.messages(conversationId, beforeSeq = null, limit = MESSAGE_CACHE_LIMIT)
        messagesState.value = messagesState.value + (conversationId to items)
    }

    private suspend fun touchConversation(message: ImMessage) {
        val existing = store.conversation(message.conversationId)
        val preview =
            ImMessagePreview
                .Builder(
                    messageId = message.id,
                    senderUserId = message.sender.userId,
                    preview = message.content.preview(),
                    sentAtMillis = message.sentAtMillis,
                ).build()
        store.upsertConversations(
            listOf(
                ImConversation
                    .Builder(message.conversationId, context.channel.id, context.channel.capabilities)
                    .setKind(existing?.kind ?: ImConversationKind.Direct)
                    .setTitle(existing?.title)
                    .setParticipantIds(existing?.participantIds.orEmpty())
                    .setLastMessage(preview)
                    .setUnreadCount(
                        if (message.direction == ImDirection.Incoming) {
                            (existing?.unreadCount ?: 0) + 1
                        } else {
                            // Sending must never clear unread messages from the other side.
                            existing?.unreadCount ?: 0
                        },
                    ).setLastSeq(maxOf(existing?.lastSeq ?: 0L, message.seq))
                    .setUpdatedAtMillis(maxOf(existing?.updatedAtMillis ?: 0L, message.sentAtMillis))
                    .build(),
            ),
        )
    }

    private fun validate(draft: ImDraft): AppResult.Failure? {
        val capabilities = context.channel.capabilities
        return when (val content = draft.content) {
            is ImContent.Text -> {
                val max = capabilities.maxTextLength
                if (max > 0 && content.text.length > max) {
                    AppResult.Failure(ImError.ContentTooLarge(max.toLong(), content.text.length.toLong()))
                } else {
                    null
                }
            }

            is ImContent.Media -> {
                if (capabilities.supportsAttachments) {
                    null
                } else {
                    AppResult.Failure(ImError.UnsupportedContent(context.channel.id, "media"))
                }
            }

            else -> {
                null
            }
        }
    }

    private fun optimistic(
        draft: ImDraft,
        status: ImDeliveryStatus,
    ): ImMessage =
        ImMessage
            .Builder(
                id = ImIds.localMessageId(draft.sentAtMillis),
                clientMessageId = draft.clientMessageId,
                conversationId = draft.conversationId,
                sender = ImSender.Builder(context.userId).setDeviceId(context.deviceId).build(),
                content = draft.content,
            ).setSeq(ImMessage.UNKNOWN_SEQ)
            .setDirection(ImDirection.Outgoing)
            .setStatus(status)
            .setSentAtMillis(draft.sentAtMillis)
            .setReplyTo(draft.replyTo)
            .setThreadId(draft.threadId)
            .setEditVersion(draft.editVersion)
            .setAttachmentManifestHash(draft.attachmentManifestHash)
            .build()

    private fun emit(event: ImEvent) {
        eventFlow.tryEmit(event)
    }

    private companion object {
        const val OUTBOX_BATCH = 16
        const val MESSAGE_CACHE_LIMIT = 200
        const val SERVER_USER_ID = "srv"
        const val DELETE_EVENT = "message.deleted"
    }
}
