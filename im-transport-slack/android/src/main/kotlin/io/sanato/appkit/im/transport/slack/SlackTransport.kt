package io.sanato.appkit.im.transport.slack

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
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Slack as a **transport** — a plaintext-free pipe between the app and our server
 * (docs/im-sdk-architecture.md §7.3.1, §8.6).
 *
 * ```
 * app ──chat.postMessage(text = compact IME1 envelope JSON)──▶ channel
 * app ◀──conversations.history(oldest = lastTs) polling────── channel
 * ```
 *
 * Only `dir = "s2c"` (and `to_did` = this device, when present) is emitted;
 * everything else in the channel — our own `c2s`, the server's control frames,
 * a human who happens to post — is dropped before the engine sees it. `bot_id`
 * is deliberately **not** used: in the personal pipeline app and server share
 * the same bot, so filtering by it silences both sides (§7.3.3 共同规则).
 *
 * Poll position is the Slack `ts` string. `conversations.history(oldest=…)`
 * filters by **creation** time, so an edit to an old message is not detected by
 * this incremental poll — v1 explicitly only guarantees new-message delivery, and
 * `resync()` re-reads from the last position. Socket Mode is the Phase 3 answer.
 */
public class SlackTransport(
    private val config: SlackTransportConfig,
    private val credentials: SlackCredentialProvider,
    private val api: SlackApi = SlackWebApi(credentials = credentials),
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
) : ImTransport {
    private val stateFlow = MutableStateFlow<ImTransportState>(ImTransportState.Idle)
    private val incomingFlow = MutableSharedFlow<ImEnvelope>(extraBufferCapacity = 128)

    private var pollJob: Job? = null

    @Volatile
    private var lastTs: String? = null

    private val seenTs =
        object : LinkedHashMap<String, Unit>(1024, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Unit>?): Boolean = size > 2048
        }

    /**
     * `clientMessageId`s whose previous `chat.postMessage` failed ambiguously
     * (e.g. network timeout). Before retrying one, we check `conversations.history`
     * with `include_all_metadata=true` so we never post a duplicate message
     * (docs/im-server-interaction.md §4.3).
     */
    private val uncertainCmids = LinkedHashSet<String>()

    override val state: StateFlow<ImTransportState> = stateFlow.asStateFlow()

    override val incoming: Flow<ImEnvelope> = incomingFlow.asSharedFlow()

    override suspend fun send(envelope: ImEnvelope): AppResult<Unit> {
        if (envelope.direction != EnvelopeDirection.C2S) {
            // Sending an s2c envelope from the app would let a device forge server
            // messages into the channel; fail closed (§7.2 dir/origin rules).
            return AppResult.Failure(ImError.Protocol("WRONG_DIRECTION", "transport only sends c2s"))
        }
        val text = ImEnvelopeCodec.encode(envelope)
        if (text.length > config.maxTextLength) {
            return AppResult.Failure(ImError.ContentTooLarge(config.maxTextLength.toLong(), text.length.toLong()))
        }
        val needsDedupeLookup = synchronized(uncertainCmids) { uncertainCmids.contains(envelope.clientMessageId) }
        if (needsDedupeLookup) {
            val alreadyPostedTs = findPostedByCmid(envelope.clientMessageId)
            if (alreadyPostedTs != null) {
                synchronized(seenTs) { seenTs[alreadyPostedTs] = Unit }
                synchronized(uncertainCmids) { uncertainCmids.remove(envelope.clientMessageId) }
                return AppResult.Success(Unit)
            }
        }
        val metadata =
            buildMap {
                put("cmid", envelope.clientMessageId)
                put("dir", EnvelopeDirection.C2S.wireValue)
                put("did", envelope.fromDeviceId)
                put("to_did", envelope.toDeviceId)
            }
        return when (val result = api.postMessage(config.messageChannelId, text, MESSAGE_EVENT_TYPE, metadata)) {
            is AppResult.Success -> {
                // Our own message may be visible to the next poll; remember its ts.
                synchronized(seenTs) { seenTs[result.data] = Unit }
                synchronized(uncertainCmids) { uncertainCmids.remove(envelope.clientMessageId) }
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
                        uncertainCmids.add(envelope.clientMessageId)
                    }
                }
                AppResult.Failure(error)
            }
        }
    }

    private suspend fun findPostedByCmid(cmid: String): String? {
        val page = api.history(config.messageChannelId, lastTs, config.historyLimit)
        if (page !is AppResult.Success) return null
        return page.data
            .firstOrNull { message ->
                message.metadata["cmid"] == cmid ||
                    message.text?.let(ImEnvelopeCodec::decode)?.clientMessageId == cmid
            }?.ts
    }

    override suspend fun connect() {
        if (pollJob?.isActive == true) return
        stateFlow.value = ImTransportState.Connecting
        when (val auth = api.authTest()) {
            is AppResult.Success -> {
                stateFlow.value = ImTransportState.Connected
                pollJob = scope.launch { pollLoop() }
            }

            is AppResult.Failure -> {
                stateFlow.value = ImTransportState.Failed(auth.error.asImError())
            }
        }
    }

    override suspend fun close() {
        pollJob?.cancel()
        pollJob = null
        stateFlow.value = ImTransportState.Idle
    }

    /** Drops the poll position so the next poll starts from "now" (see `ImTransport.resetCursor`). */
    override fun resetCursor() {
        lastTs = null
        synchronized(seenTs) { seenTs.clear() }
    }

    private suspend fun pollLoop() {
        var attempt = 0
        var emptyPolls = 0
        // `isActive` from the *current* coroutine, not from `pollJob`: the job
        // reference is assigned only after `launch` returns, and with an immediate
        // dispatcher the loop would otherwise see `null` and exit on the first tick.
        while (currentCoroutineContext().isActive) {
            when (val page = api.history(config.messageChannelId, lastTs, config.historyLimit)) {
                is AppResult.Success -> {
                    attempt = 0
                    if (stateFlow.value != ImTransportState.Connected) {
                        stateFlow.value = ImTransportState.Connected
                    }
                    val messages = page.data.sortedBy { it.ts.asSlackTs() }
                    var delivered = 0
                    messages.forEach { message ->
                        if (advance(message.ts)) delivered += emitIfOurs(message)
                    }
                    emptyPolls = if (delivered == 0) emptyPolls + 1 else 0
                    // Never burst below pollIntervalMillis: Slack throttles
                    // conversations.history aggressively for non-Marketplace apps.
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

    private suspend fun emitIfOurs(message: SlackMessage): Int {
        val envelope = message.text?.let(ImEnvelopeCodec::decode) ?: return 0
        if (envelope.direction != EnvelopeDirection.S2C) return 0
        if (envelope.toDeviceId.isNotEmpty() && envelope.toDeviceId != config.selfDeviceId) return 0
        if (envelope.fromDeviceId.isNotEmpty() && envelope.fromDeviceId == config.selfDeviceId) return 0
        incomingFlow.emit(envelope)
        return 1
    }

    /** @return `true` when [ts] is new (and updates the cursor). */
    private fun advance(ts: String): Boolean {
        synchronized(seenTs) {
            if (seenTs.containsKey(ts)) return false
            seenTs[ts] = Unit
        }
        val current = lastTs
        if (current == null || ts.asSlackTs() > current.asSlackTs()) lastTs = ts
        return true
    }

    private companion object {
        const val MESSAGE_EVENT_TYPE = "im_sdk_msg"
        const val MAX_UNCERTAIN_CMIDS = 256
    }
}

/**
 * Slack `ts` comparison **without** floating point.
 *
 * `"1733310000.123456"` lose precision as a `Double` and two messages in the same
 * second can compare equal, so the comparison is integer-part first, then the
 * fractional part as a fixed-width numeric string (§7.3.2 坑 4).
 */
internal fun String.asSlackTs(): ComparableSlackTs {
    val dot = indexOf('.')
    return if (dot < 0) {
        ComparableSlackTs(this, "")
    } else {
        ComparableSlackTs(substring(0, dot), substring(dot + 1))
    }
}

internal class ComparableSlackTs(
    private val seconds: String,
    private val fraction: String,
) : Comparable<ComparableSlackTs> {
    override fun compareTo(other: ComparableSlackTs): Int {
        val bySeconds = seconds.padStart(16, '0').compareTo(other.seconds.padStart(16, '0'))
        if (bySeconds != 0) return bySeconds
        val width = maxOf(fraction.length, other.fraction.length)
        return fraction.padEnd(width, '0').compareTo(other.fraction.padEnd(width, '0'))
    }

    override fun toString(): String = if (fraction.isEmpty()) seconds else "$seconds.$fraction"
}
