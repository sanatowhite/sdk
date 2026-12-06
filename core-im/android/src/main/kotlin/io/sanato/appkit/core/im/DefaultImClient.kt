package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.crypto.Ime1ContentType
import io.sanato.appkit.core.im.crypto.Ime1Direction
import io.sanato.appkit.core.im.crypto.Ime1Header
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
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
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
 * 4. **Only a contiguous watermark is acked.** A hole stops the ack until the
 *    missing sequence arrives, at which point buffered out-of-order sequences
 *    coalesce and advance the watermark in one step (§4.5).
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
    private var coordinator: ImSessionCoordinator? = null

    public constructor(
        context: ImClientContext,
        transport: ImTransport,
        store: ImStore,
        sealer: ImSealer,
        sessions: ImSessionProvider,
        scope: CoroutineScope,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
        clock: () -> Long = System::currentTimeMillis,
        logger: ImLogger = ImLogger.None,
        retryPolicy: ImRetryPolicy = ImRetryPolicy.default(),
        coordinator: ImSessionCoordinator?,
    ) : this(context, transport, store, sealer, sessions, scope, ioDispatcher, clock, logger, retryPolicy) {
        this.coordinator = coordinator
    }

    private var job = SupervisorJob(scope.coroutineContext[Job])
    private var workerScope = CoroutineScope(scope.coroutineContext + job + ioDispatcher)

    private val connectionState = MutableStateFlow<ImConnectionState>(ImConnectionState.Connecting)

    /** The dskId the current transport cursor belongs to; null before the first connect. */
    @Volatile
    private var lastConnectedDskId: Int? = null
    private val eventFlow =
        MutableSharedFlow<ImEvent>(replay = 0, extraBufferCapacity = 64, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    private val channelsState = MutableStateFlow(listOf(context.channel))
    private val conversationsState = MutableStateFlow<List<ImConversation>>(emptyList())
    private val messagesState = MutableStateFlow<Map<String, List<ImMessage>>>(emptyMap())

    private val outboxSignal = Channel<Unit>(Channel.CONFLATED)
    private val started = AtomicBoolean(false)
    private val watermarkMutex = Mutex()
    private val bufferedSyncSeqs = HashMap<String, MutableSet<Long>>()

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
        val existing = store.messageByClientId(draft.clientMessageId)
        val optimistic = optimistic(draft, ImDeliveryStatus.Sending, existingId = existing?.id)
        if (!draft.isMutation()) {
            store.upsertMessages(listOf(optimistic))
            // The conversation row must exist before the server echoes anything back,
            // otherwise the first outgoing message shows up in no conversation.
            touchConversation(optimistic, incrementUnread = false)
            reload(draft.conversationId)
        }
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
        return when (val result = send(draft)) {
            is AppResult.Success -> {
                val updated =
                    existing.copy(
                        content = content,
                        editedAtMillis = draft.sentAtMillis,
                        editVersion = draft.editVersion,
                    )
                store.upsertMessages(listOf(updated))
                reload(existing.conversationId)
                AppResult.Success(updated)
            }

            is AppResult.Failure -> {
                result
            }
        }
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
        // A handshake can hand out a new dskId at any time (cold start, rotation). Once that happens
        // the carrier's read position points at envelopes sealed for keys we no longer hold, so it is
        // reset before the receive loop starts — otherwise every launch re-reads the channel and
        // reports a crypto error on perfectly healthy traffic.
        val lastDskId = lastConnectedDskId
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
        if (lastDskId != null && lastDskId != session.dskId) {
            logger.info("im_transport_cursor_reset", mapOf("previous_dsk_id" to lastDskId.toString(), "dsk_id" to session.dskId.toString()))
            transport.resetCursor()
        }
        lastConnectedDskId = session.dskId
        ensureWorkers()
        transport.connect()
        reloadAll()
        if (transport.state.value is ImTransportState.Connected) {
            connectionState.value = ImConnectionState.Connected(session.sessionId)
        }
        return AppResult.Success(Unit)
    }

    override suspend fun resync() {
        watermarkMutex.withLock { bufferedSyncSeqs.clear() }
        transport.close()
        transport.connect()
        reloadAll()
    }

    override fun close() {
        // Non-suspending on purpose: sign-out must not block the main thread, and
        // the transport teardown needs a scope that outlives this call.
        started.set(false)
        job.cancel()
        scope.launch(ioDispatcher) {
            watermarkMutex.withLock { bufferedSyncSeqs.clear() }
            transport.close()
        }
    }

    // ── workers ───────────────────────────────────────────────────────

    private fun ensureWorkers() {
        if (!started.compareAndSet(false, true)) return
        if (!job.isActive) {
            job = SupervisorJob(scope.coroutineContext[Job])
            workerScope = CoroutineScope(scope.coroutineContext + job + ioDispatcher)
        }
        workerScope.launch { observeTransportState() }
        workerScope.launch { receiveLoop() }
        workerScope.launch { outboxLoop() }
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
                            is AppResult.Failure -> ImConnectionState.Failed(session.error.asImError())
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
        val capturedEpoch = currentEpoch()
        // Anti-loop rules (§7.3.3.3): in the shared-bot Slack pipeline `bot_id` is
        // useless, so direction + addressing + own-device id is the whole filter.
        if (envelope.direction != EnvelopeDirection.S2C) return
        if (envelope.toDeviceId.isNotEmpty() && envelope.toDeviceId != context.deviceId) return
        if (envelope.fromDeviceId.isNotEmpty() && envelope.fromDeviceId == context.deviceId) return

        val type = Ime1ContentType.fromWireName(envelope.contentType)
        if (type == null) {
            logger.warn("im_unknown_content_type", mapOf("cid" to envelope.conversationId))
            emit(ImEvent.Warning(ImError.Protocol("UNKNOWN_CONTENT_TYPE", envelope.contentType)))
            return
        }

        val header =
            try {
                Ime1Header.parse(envelope.sealed)
            } catch (e: Exception) {
                logger.error("im_header_invalid", mapOf("cid" to envelope.conversationId))
                emit(ImEvent.Warning(ImError.Crypto(e.message ?: "invalid header", e)))
                return
            }

        val routing =
            Ime1Routing
                .Builder(
                    conversationId = envelope.conversationId,
                    clientMessageId = envelope.clientMessageId,
                    senderUserId = envelope.fromUserId,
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

        val plaintext = openWithRotationFallback(envelope, header.dskId, routing) ?: return
        if (!isCurrentEpoch(capturedEpoch)) return

        val content = ImContentCodec.decode(type, plaintext)

        // A receipt is not a message: it says "the hub accepted the one you sent". Showing it in the
        // conversation would be noise, and storing it would put it in history forever.
        if (content is ImContent.Receipt) {
            markDelivered(content, envelope)
            return
        }

        val isDelete = content is ImContent.System && content.code == DELETE_EVENT

        if (isDelete) {
            handleDelete(envelope, content, capturedEpoch)
            return
        }

        if (envelope.editTargetId != null) {
            handleEdit(envelope, content, capturedEpoch)
            return
        }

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
                    if (envelope.clientSentAtMillis > 0) {
                        envelope.clientSentAtMillis
                    } else {
                        envelope.serverTs
                    },
                ).setReplyTo(envelope.replyTo)
                .setThreadId(envelope.threadId)
                .setEditVersion(envelope.editVersion)
                .setAttachmentManifestHash(envelope.attachmentManifestHash)
                .setChannelRef(
                    ImChannelRef
                        .Builder(context.channel.id, envelope.conversationId)
                        .setExternalMessageId(envelope.id)
                        .setExternalThreadId(envelope.threadId)
                        .build(),
                ).build()

        if (!isCurrentEpoch(capturedEpoch)) return
        store.upsertMessages(listOf(message))
        touchConversation(message, incrementUnread = existing == null)
        reload(message.conversationId)
        emit(if (existing == null) ImEvent.MessageReceived(message) else ImEvent.MessageUpdated(message))
        advanceWatermark(message.conversationId, envelope.syncSeq)
    }

    private suspend fun openWithRotationFallback(
        envelope: ImEnvelope,
        dskId: Int,
        routing: Ime1Routing,
    ): ByteArray? {
        val session =
            when (val result = sessions.sessionForDskId(dskId)) {
                is AppResult.Success -> {
                    result.data
                }

                is AppResult.Failure -> {
                    emit(ImEvent.Warning(result.error.asImError()))
                    return null
                }
            }
        // An envelope sealed for a session we no longer hold can never be opened: the DSK that
        // wrapped its CEK was zeroized when the session was retired (a cold start always retires the
        // previous one). This is the normal case after an app restart, because the Slack channel
        // still holds the whole history and the transport re-reads it from the start.
        //
        // Reporting it as a crypto failure is wrong twice over: nothing is broken, and the user sees
        // "crypto error: authentication failed" on a channel that is working. The authoritative copy
        // is re-wrapped for the *current* DSK by the hub on the next sync, so the correct action is
        // to skip this envelope and let that copy arrive.
        if (dskId != session.dskId) {
            logger.debug(
                "im_skip_retired_session_envelope",
                mapOf("cid" to envelope.conversationId, "dsk_id" to dskId.toString(), "active_dsk_id" to session.dskId.toString()),
            )
            return null
        }
        try {
            return sealer.open(envelope.sealed, routing, session, Ime1Direction.S2C)
        } catch (e: ImError) {
            // If the server rotated to a newer dskId while we were idle, do one
            // forced session refresh before declaring a crypto failure.
            if (dskId > session.dskId) {
                val refreshed = sessions.session(forceRefresh = true)
                if (refreshed is AppResult.Success) {
                    try {
                        return sealer.open(envelope.sealed, routing, refreshed.data, Ime1Direction.S2C)
                    } catch (retryError: ImError) {
                        logger.error("im_decrypt_failed", mapOf("cid" to envelope.conversationId))
                        emit(ImEvent.Warning(retryError))
                        return null
                    }
                }
            }
            logger.error("im_decrypt_failed", mapOf("cid" to envelope.conversationId))
            emit(ImEvent.Warning(e))
            return null
        }
    }

    /**
     * Flips the local row to `Delivered` when the hub confirms it stored the message.
     *
     * `Receipt.messageId` carries the **client** message id: that is the only id the sender knew when
     * it wrote the message, and it is what the local row is keyed by.
     */
    private suspend fun markDelivered(receipt: ImContent.Receipt, envelope: ImEnvelope) {
        val target = store.messageByClientId(receipt.messageId)
        if (target == null) {
            advanceWatermark(envelope.conversationId, envelope.syncSeq)
            return
        }
        if (target.status == ImDeliveryStatus.Delivered || target.status == ImDeliveryStatus.Read) {
            advanceWatermark(envelope.conversationId, envelope.syncSeq)
            return
        }
        val updated = target.copy(status = ImDeliveryStatus.Delivered)
        store.upsertMessages(listOf(updated))
        reload(updated.conversationId)
        emit(ImEvent.MessageUpdated(updated))
        advanceWatermark(envelope.conversationId, envelope.syncSeq)
    }

    private suspend fun handleEdit(
        envelope: ImEnvelope,
        content: ImContent,
        capturedEpoch: Long,
    ) {
        val targetId = envelope.editTargetId ?: return
        val target = store.messageById(targetId)
        if (target != null) {
            if (envelope.editVersion > target.editVersion) {
                val updated =
                    target.copy(
                        content = content,
                        editedAtMillis = envelope.serverTs.takeIf { it > 0 } ?: clock(),
                        editVersion = envelope.editVersion,
                        attachmentManifestHash = envelope.attachmentManifestHash ?: target.attachmentManifestHash,
                    )
                if (!isCurrentEpoch(capturedEpoch)) return
                store.upsertMessages(listOf(updated))
                reload(updated.conversationId)
                emit(ImEvent.MessageUpdated(updated))
            }
        }
        advanceWatermark(envelope.conversationId, envelope.syncSeq)
    }

    private suspend fun handleDelete(
        envelope: ImEnvelope,
        content: ImContent.System,
        capturedEpoch: Long,
    ) {
        val targetId = envelope.editTargetId ?: content.text
        if (targetId != null) {
            val target = store.messageById(targetId)
            if (target != null && !target.isDeleted) {
                val deleted =
                    target.copy(
                        content = content,
                        deletedAtMillis = envelope.serverTs.takeIf { it > 0 } ?: clock(),
                        editVersion = maxOf(target.editVersion, envelope.editVersion),
                    )
                if (!isCurrentEpoch(capturedEpoch)) return
                store.upsertMessages(listOf(deleted))
                reload(deleted.conversationId)
                emit(ImEvent.MessageDeleted(deleted.conversationId, deleted.id))
            }
        }
        advanceWatermark(envelope.conversationId, envelope.syncSeq)
    }

    private suspend fun advanceWatermark(
        conversationId: String,
        syncSeq: Long,
    ) {
        if (syncSeq <= 0) return
        var ackTarget: Long? = null
        var gap: Pair<Long, Long>? = null
        watermarkMutex.withLock {
            val current = store.contiguousSyncSeq(conversationId)
            // No watermark yet means this is the first message after a cold start. The carrier
            // keeps the whole history in the channel while the device only sees what was re-wrapped
            // for its current session, so "the first syncSeq I see is 14" is normal, not a gap.
            // Reporting it made every launch show "同步缺口，正在补拉" on a healthy channel.
            if (current == 0L) {
                store.setContiguousSyncSeq(conversationId, syncSeq)
                return
            }
            if (syncSeq <= current) return
            val buffered = bufferedSyncSeqs.getOrPut(conversationId) { HashSet() }
            if (syncSeq == current + 1) {
                var next = syncSeq
                while (buffered.remove(next + 1)) {
                    next++
                }
                if (buffered.isEmpty()) bufferedSyncSeqs.remove(conversationId)
                store.setContiguousSyncSeq(conversationId, next)
                ackTarget = next
            } else {
                buffered.add(syncSeq)
                gap = (current + 1) to syncSeq
            }
        }
        ackTarget?.let { transport.ack(conversationId, it) }
        gap?.let { (expected, received) -> emit(ImEvent.GapDetected(conversationId, expected, received)) }
    }

    private suspend fun outboxLoop() {
        while (workerScope.isActive) {
            val drafts = store.pendingOutbox(OUTBOX_BATCH)
            if (drafts.isEmpty()) {
                outboxSignal.receive()
                continue
            }
            drafts.forEach { draft -> deliver(draft) }
        }
    }

    private suspend fun deliver(draft: ImDraft) {
        val capturedEpoch = currentEpoch()
        val existingId = store.messageByClientId(draft.clientMessageId)?.id
        var attempt = 1
        var refreshedSession = false
        while (workerScope.isActive && isCurrentEpoch(capturedEpoch)) {
            store.markSending(draft.clientMessageId)
            when (val result = sealAndSend(draft)) {
                is AppResult.Success -> {
                    if (!isCurrentEpoch(capturedEpoch)) return
                    if (draft.isMutation()) {
                        store.removeDraft(draft.clientMessageId)
                    } else {
                        store.markSent(
                            draft.clientMessageId,
                            optimistic(draft, ImDeliveryStatus.Sent, existingId = existingId),
                        )
                        reload(draft.conversationId)
                    }
                    logger.info("im_send_sent", mapOf("cid" to draft.conversationId))
                    return
                }

                is AppResult.Failure -> {
                    val error = result.error.asImError()
                    if (error is ImError.SessionExpired && !refreshedSession) {
                        refreshedSession = true
                        val refreshed = sessions.session(forceRefresh = true)
                        if (refreshed is AppResult.Success) {
                            continue
                        }
                    }
                    val retryable = error.retryable && attempt < retryPolicy.maxAttempts
                    if (retryable) {
                        val backoff = retryPolicy.delayFor(attempt)
                        val wait =
                            if (error is ImError.RateLimited) {
                                maxOf(error.retryAfterMillis, backoff)
                            } else {
                                backoff
                            }
                        delay(wait)
                        attempt++
                        continue
                    }
                    if (!isCurrentEpoch(capturedEpoch)) return
                    store.markFailed(draft.clientMessageId, error)
                    if (!draft.isMutation()) {
                        store.upsertMessages(
                            listOf(optimistic(draft, ImDeliveryStatus.Failed, existingId = existingId)),
                        )
                        reload(draft.conversationId)
                    }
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
                .setAttachmentManifestHash(draft.attachmentManifestHash)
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
                .setAttachmentManifestHash(draft.attachmentManifestHash)
                // Only a create needs a receipt: an edit already implies the original was accepted.
                .setWantReceipt(draft.editTargetMessageId == null)
                .build()
        return transport.send(envelope)
    }

    // ── state helpers ─────────────────────────────────────────────────

    private fun currentEpoch(): Long = coordinator?.epoch ?: 0L

    private fun isCurrentEpoch(captured: Long): Boolean = (coordinator?.epoch ?: 0L) == captured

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

    private suspend fun touchConversation(
        message: ImMessage,
        incrementUnread: Boolean,
    ) {
        val existing = store.conversation(message.conversationId)
        val preview =
            ImMessagePreview
                .Builder(
                    messageId = message.id,
                    senderUserId = message.sender.userId,
                    preview = message.content.preview(),
                    sentAtMillis = message.sentAtMillis,
                ).build()
        val lastMessage =
            if (existing?.lastMessage == null || message.sentAtMillis >= existing.lastMessage.sentAtMillis) {
                preview
            } else {
                existing.lastMessage
            }
        store.upsertConversations(
            listOf(
                ImConversation
                    .Builder(message.conversationId, context.channel.id, context.channel.capabilities)
                    .setKind(existing?.kind ?: ImConversationKind.Direct)
                    .setTitle(existing?.title)
                    .setParticipantIds(existing?.participantIds.orEmpty())
                    .setLastMessage(lastMessage)
                    .setUnreadCount(
                        if (incrementUnread && message.direction == ImDirection.Incoming) {
                            (existing?.unreadCount ?: 0) + 1
                        } else {
                            // Sending or receiving duplicates must never corrupt unread count.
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
        val max = capabilities.maxTextLength
        return when (val content = draft.content) {
            is ImContent.Text -> {
                val utf8Bytes = content.text.toByteArray(Charsets.UTF_8).size
                if (max > 0 && utf8Bytes > max) {
                    AppResult.Failure(ImError.ContentTooLarge(max.toLong(), utf8Bytes.toLong()))
                } else {
                    null
                }
            }

            is ImContent.Markdown -> {
                val utf8Bytes = content.markdown.toByteArray(Charsets.UTF_8).size
                if (max > 0 && utf8Bytes > max) {
                    AppResult.Failure(ImError.ContentTooLarge(max.toLong(), utf8Bytes.toLong()))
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

    private fun ImDraft.isMutation(): Boolean = editTargetMessageId != null

    private fun optimistic(
        draft: ImDraft,
        status: ImDeliveryStatus,
        existingId: String? = null,
    ): ImMessage =
        ImMessage
            .Builder(
                id = existingId ?: ImIds.localMessageId(draft.sentAtMillis),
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
