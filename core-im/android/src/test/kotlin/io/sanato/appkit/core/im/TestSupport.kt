package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.crypto.Ime1KeySchedule
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow

/** Transport double: records sends, lets a test push inbound envelopes. */
internal class FakeImTransport : ImTransport {
    private val stateFlow = MutableStateFlow<ImTransportState>(ImTransportState.Idle)
    private val incomingFlow = MutableSharedFlow<ImEnvelope>(extraBufferCapacity = 64)

    val sent = mutableListOf<ImEnvelope>()
    val acked = mutableListOf<Pair<String, Long>>()

    /** Queued results for the next `send` calls; empty = success. */
    val sendResults = ArrayDeque<AppResult<Unit>>()

    override val state: StateFlow<ImTransportState> = stateFlow.asStateFlow()

    override val incoming: Flow<ImEnvelope> = incomingFlow.asSharedFlow()

    override suspend fun send(envelope: ImEnvelope): AppResult<Unit> {
        if (sendResults.isNotEmpty()) {
            val result = sendResults.removeFirst()
            if (result is AppResult.Failure) return result
        }
        sent += envelope
        return AppResult.Success(Unit)
    }

    override suspend fun ack(
        conversationId: String,
        contiguousSyncSeq: Long,
    ): AppResult<Unit> {
        acked += conversationId to contiguousSyncSeq
        return AppResult.Success(Unit)
    }

    override suspend fun connect() {
        stateFlow.value = ImTransportState.Connected
    }

    override suspend fun close() {
        stateFlow.value = ImTransportState.Idle
    }

    suspend fun emit(envelope: ImEnvelope) {
        incomingFlow.emit(envelope)
    }
}

internal fun testKeys(
    deviceId: String,
    dskId: Int = 42,
    sessionId: String = "sess_test",
): ImSession =
    ImSession(
        deviceId = deviceId,
        sessionId = sessionId,
        dskId = dskId,
        serverKeyId = "sik_1",
        expiresAtMillis = Long.MAX_VALUE,
        keys =
            Ime1KeySchedule.derive(
                masterSecret = ByteArray(32) { 1 },
                transcript = ByteArray(16) { 2 },
                deviceId = deviceId,
                sessionId = sessionId,
                dskId = dskId,
            ),
    )

internal fun testChannel(
    supportsAttachments: Boolean = false,
    maxTextLength: Int = 3500,
): ImChannel =
    ImChannel
        .Builder(
            id = "ch_slack_1",
            provider = "slack",
            capabilities =
                ImCapabilities
                    .Builder()
                    .setSupportsEdit(true)
                    .setSupportsDeleteForEveryone(true)
                    .setSupportsAttachments(supportsAttachments)
                    .setMaxTextLength(maxTextLength)
                    .setMaxAttachmentBytes(if (supportsAttachments) 100L else 0L)
                    .build(),
        ).setHealth(ImChannelHealth.Ok)
        .build()

internal fun testContext(
    deviceId: String = "dev_a",
    userId: String = "owner",
    channel: ImChannel = testChannel(),
): ImClientContext =
    ImClientContext
        .Builder(deviceId, userId, channel)
        .build()
