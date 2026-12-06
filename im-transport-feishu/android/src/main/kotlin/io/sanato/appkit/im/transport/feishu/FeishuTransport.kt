package io.sanato.appkit.im.transport.feishu

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.EnvelopeDirection
import io.sanato.appkit.core.im.ImEnvelope
import io.sanato.appkit.core.im.ImEnvelopeCodec
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.ImTransport
import io.sanato.appkit.core.im.ImTransportState
import io.sanato.appkit.core.im.asImError
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Feishu (Lark) as a **transport** — a plaintext-free pipe between the app and
 * our server (docs/im-sdk-architecture.md §7.5, §8.6).
 *
 * ```
 * app ──POST /open-apis/im/v1/messages(text = compact IME1 envelope JSON)──▶ chat
 * app ◀──GET  /open-apis/im/v1/messages(start_time = lastSecond)──────────── chat
 * ```
 *
 * Only `dir = "s2c"` (and `to_did` = this device, when present) is emitted;
 * everything else in the chat — our own `c2s`, the server's control frames, a
 * human who happens to post — is dropped before the engine sees it. Sender type
 * is deliberately **not** used: in the personal pipeline app and server share
 * the same bot, so filtering by `sender_type == "app"` silences both sides
 * (§7.3.3 共同规则, carried over verbatim to Feishu).
 *
 * Poll position is the last message's `create_time` **in seconds** (Feishu's
 * `start_time` unit), which is an *inclusive* bound — messages created in that
 * same second are re-delivered and deduped by `message_id`. Edits to an old
 * message are not detected by this incremental poll; v1 explicitly only
 * guarantees new-message delivery, and `resync()` re-reads from the start.
 *
 * Idempotency: `send()` passes the envelope's `clientMessageId` as Feishu's
 * `uuid` (≤ 50 chars, 1 h dedupe window), so a retried post cannot duplicate.
 * On an ambiguous network failure the transport still checks history first, so a
 * carrier that accepted the message but dropped the response does not look like a
 * new send.
 */
public class FeishuTransport(
    private val config: FeishuTransportConfig,
    private val credentials: FeishuCredentialProvider,
    private val api: FeishuApi = FeishuOpenApi(credentials = credentials),
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val clock: () -> Long = System::currentTimeMillis,
) : ImTransport {
    private val stateFlow = MutableStateFlow<ImTransportState>(ImTransportState.Idle)
    private val incomingFlow = MutableSharedFlow<ImEnvelope>(extraBufferCapacity = 128)

    private var pollJob: Job? = null

    @Volatile
    private var lastCreateTimeSeconds: Long? = null

    private val seenMessageIds =
        object : LinkedHashMap<String, Unit>(1024, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Unit>?): Boolean = size > 2048
        }

    /**
     * `clientMessageId`s whose previous send failed ambiguously (timeout, 5xx).
     * Before retrying one, history is checked so a carrier that accepted the
     * message is not asked to accept it twice (the `uuid` is the backstop, this
     * is the fast path).
     */
    private val uncertainCmids = LinkedHashSet<String>()

    override val state: StateFlow<ImTransportState> = stateFlow.asStateFlow()

    override val incoming: Flow<ImEnvelope> = incomingFlow.asSharedFlow()

    override suspend fun send(envelope: ImEnvelope): AppResult<Unit> {
        if (envelope.direction != EnvelopeDirection.C2S) {
            // Sending an s2c envelope from the app would let a device forge server
            // messages into the chat; fail closed (§7.2 dir/origin rules).
            return AppResult.Failure(ImError.Protocol("WRONG_DIRECTION", "transport only sends c2s"))
        }
        val text = ImEnvelopeCodec.encode(envelope)
        if (text.length > config.maxTextLength) {
            return AppResult.Failure(ImError.ContentTooLarge(config.maxTextLength.toLong(), text.length.toLong()))
        }
        val cmid = envelope.clientMessageId
        if (cmid.length > FeishuApi.MAX_UUID_LENGTH) {
            return AppResult.Failure(ImError.Protocol("CMID_TOO_LONG", "max ${FeishuApi.MAX_UUID_LENGTH} chars"))
        }
        val needsDedupeLookup = synchronized(uncertainCmids) { uncertainCmids.contains(cmid) }
        if (needsDedupeLookup) {
            val alreadyPostedId = findPostedByCmid(cmid)
            if (alreadyPostedId != null) {
                synchronized(seenMessageIds) { seenMessageIds[alreadyPostedId] = Unit }
                synchronized(uncertainCmids) { uncertainCmids.remove(cmid) }
                return AppResult.Success(Unit)
            }
        }
        return when (val result = api.sendText(config.messageChatId, text, uuid = cmid)) {
            is AppResult.Success -> {
                // Our own message may be visible to the next poll; remember its id.
                synchronized(seenMessageIds) { seenMessageIds[result.data] = Unit }
                synchronized(uncertainCmids) { uncertainCmids.remove(cmid) }
                AppResult.Success(Unit)
            }

            is AppResult.Failure -> {
                val error = result.error.asImError()
                if (error is ImError.Network || error is ImError.Unknown) {
                    synchronized(uncertainCmids) {
                        if (uncertainCmids.size >= MAX_UNCERTAIN_CMIDS) {
                            uncertainCmids.iterator().let {
                                it.next()
                                it.remove()
                            }
                        }
                        uncertainCmids.add(cmid)
                    }
                }
                AppResult.Failure(error)
            }
        }
    }

    /**
     * Looks back ten minutes: an ambiguous send is retried quickly, and Feishu's
     * history API has no "by uuid" lookup, so the only evidence is the envelope
     * text already sitting in the chat.
     */
    private suspend fun findPostedByCmid(cmid: String): String? {
        val from = (clock() / 1_000L - LOOKBACK_SECONDS).coerceAtLeast(0L)
        val page = api.history(config.messageChatId, from, config.historyLimit)
        if (page !is AppResult.Success) return null
        return page.data
            .firstOrNull { message ->
                message.text?.let(ImEnvelopeCodec::decode)?.clientMessageId == cmid
            }?.messageId
    }

    override suspend fun connect() {
        if (pollJob?.isActive == true) return
        stateFlow.value = ImTransportState.Connecting
        when (val bot = api.botInfo()) {
            is AppResult.Success -> {
                stateFlow.value = ImTransportState.Connected
                pollJob = scope.launch { pollLoop() }
            }

            is AppResult.Failure -> {
                stateFlow.value = ImTransportState.Failed(bot.error.asImError())
            }
        }
    }

    override suspend fun close() {
        pollJob?.cancel()
        pollJob = null
        stateFlow.value = ImTransportState.Idle
    }

    /** Drops the poll position so the next poll re-reads the chat from the start. */
    override fun resetCursor() {
        lastCreateTimeSeconds = null
        synchronized(seenMessageIds) { seenMessageIds.clear() }
    }

    private suspend fun pollLoop() {
        var attempt = 0
        var emptyPolls = 0
        // `isActive` from the *current* coroutine, not from `pollJob`: the job
        // reference is assigned only after `launch` returns.
        while (currentCoroutineContext().isActive) {
            when (val page = api.history(config.messageChatId, lastCreateTimeSeconds, config.historyLimit)) {
                is AppResult.Success -> {
                    attempt = 0
                    if (stateFlow.value != ImTransportState.Connected) {
                        stateFlow.value = ImTransportState.Connected
                    }
                    val messages = page.data.sortedBy { it.createTimeMillis }
                    var delivered = 0
                    messages.forEach { message ->
                        if (advance(message)) delivered += emitIfOurs(message)
                    }
                    emptyPolls = if (delivered == 0) emptyPolls + 1 else 0
                    // Empty chats are cheap, but do not hammer the tenant quota:
                    // back off after a few idle polls, never below pollInterval.
                    val wait =
                        when {
                            delivered > 0 -> config.pollIntervalMillis
                            emptyPolls < 6 -> config.pollIntervalMillis
                            else -> (config.pollIntervalMillis * 3).coerceAtMost(config.maxPollBackoffMillis)
                        }
                    delay(wait)
                }

                is AppResult.Failure -> {
                    val error = page.error.asImError()
                    when (error) {
                        is ImError.RateLimited -> {
                            stateFlow.value = ImTransportState.Reconnecting(attempt, error.retryAfterMillis, error)
                            delay(error.retryAfterMillis)
                        }

                        is ImError.NotAuthenticated, is ImError.ChannelUnavailable -> {
                            stateFlow.value = ImTransportState.Failed(error)
                            return
                        }

                        else -> {
                            attempt++
                            val wait =
                                (config.pollIntervalMillis shl attempt.coerceAtMost(4))
                                    .coerceAtMost(config.maxPollBackoffMillis)
                            stateFlow.value = ImTransportState.Reconnecting(attempt, wait, error)
                            delay(wait)
                        }
                    }
                }
            }
        }
    }

    private suspend fun emitIfOurs(message: FeishuMessage): Int {
        if (message.deleted) return 0
        val envelope = message.text?.let(ImEnvelopeCodec::decode) ?: return 0
        if (envelope.direction != EnvelopeDirection.S2C) return 0
        if (envelope.toDeviceId.isNotEmpty() && envelope.toDeviceId != config.selfDeviceId) return 0
        if (envelope.fromDeviceId.isNotEmpty() && envelope.fromDeviceId == config.selfDeviceId) return 0
        incomingFlow.emit(envelope)
        return 1
    }

    /** @return `true` when the message is new (and updates the cursor). */
    private fun advance(message: FeishuMessage): Boolean {
        synchronized(seenMessageIds) {
            if (seenMessageIds.containsKey(message.messageId)) return false
            seenMessageIds[message.messageId] = Unit
        }
        if (message.createTimeMillis > 0L) {
            // `start_time` is inclusive and in seconds; the second is the cursor,
            // dedupe above is what prevents re-delivery inside it.
            val second = message.createTimeMillis / 1_000L
            val current = lastCreateTimeSeconds
            if (current == null || second > current) lastCreateTimeSeconds = second
        }
        return true
    }

    private companion object {
        const val MAX_UNCERTAIN_CMIDS = 256
        const val LOOKBACK_SECONDS = 600L
    }
}
