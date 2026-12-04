package io.sanato.appkit.im.transport.firebase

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
 * Firebase Realtime Database as a **domain-free relay** between app and server
 * (docs/im-sdk-architecture.md §7.6, §8.7).
 *
 * ```
 * app ──PUT /c2s/{uid}/{cmid}──────────────▶ RTDB ──Admin SDK 出站监听──▶ server
 * app ◀──SSE /s2c/{uid}/{deviceId}────────── RTDB ◀──server 实时重包 CEK──┘
 * ```
 *
 * Why this is the production-capable no-domain path, unlike a baked-in `xoxb-`:
 * every device holds only its **own** Firebase ID token, the Security Rules bind
 * `/c2s/{uid}` and `/s2c/{uid}` to `request.auth.uid`, and the Admin SDK service
 * account stays on the server. The relay only ever sees `IME1` ciphertext.
 *
 * **Geography red line**: Firebase is not officially supported in mainland China
 * (§7.6.5). Use this transport for overseas users; domestic deployments need a
 * self-hosted relay.
 */
public class FirebaseTransport(
    private val config: FirebaseTransportConfig,
    private val tokens: FirebaseIdTokenProvider,
    private val driver: FirebaseRelayDriver = RtdbRestDriver(config, tokens),
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
) : ImTransport {
    private val stateFlow = MutableStateFlow<ImTransportState>(ImTransportState.Idle)
    private val incomingFlow = MutableSharedFlow<ImEnvelope>(extraBufferCapacity = 256)

    private var streamJob: Job? = null

    @Volatile
    private var lastAckedSyncSeq: Long = 0L

    override val state: StateFlow<ImTransportState> = stateFlow.asStateFlow()

    override val incoming: Flow<ImEnvelope> = incomingFlow.asSharedFlow()

    override suspend fun send(envelope: ImEnvelope): AppResult<Unit> {
        if (envelope.direction != EnvelopeDirection.C2S) {
            return AppResult.Failure(ImError.Protocol("WRONG_DIRECTION", "transport only sends c2s"))
        }
        // The path IS the idempotency key: a retry with the same cmid overwrites
        // the same node instead of producing a second message (§7.6.3).
        val path = "${config.c2sRoot.trimStart('/')}/${envelope.clientMessageId}"
        return when (val result = driver.put(path, ImEnvelopeCodec.encode(envelope))) {
            is AppResult.Success -> AppResult.Success(Unit)
            is AppResult.Failure -> AppResult.Failure(result.error.asImError())
        }
    }

    override suspend fun ack(
        conversationId: String,
        contiguousSyncSeq: Long,
    ): AppResult<Unit> {
        if (contiguousSyncSeq <= lastAckedSyncSeq) return AppResult.Success(Unit)
        val path = config.cursorPath.trimStart('/')
        val payload = """{"lastAckedSyncSeq":$contiguousSyncSeq,"conversationId":"${escape(conversationId)}"}"""
        return when (val result = driver.put(path, payload)) {
            is AppResult.Success -> {
                lastAckedSyncSeq = contiguousSyncSeq
                AppResult.Success(Unit)
            }

            is AppResult.Failure -> {
                AppResult.Failure(result.error.asImError())
            }
        }
    }

    override suspend fun connect() {
        if (streamJob?.isActive == true) return
        stateFlow.value = ImTransportState.Connecting
        when (val token = tokens.token()) {
            is AppResult.Failure -> {
                stateFlow.value = ImTransportState.Failed(token.error.asImError())
                return
            }

            is AppResult.Success -> {
                Unit
            }
        }
        stateFlow.value = ImTransportState.Connected
        streamJob = scope.launch { streamLoop() }
    }

    override suspend fun close() {
        streamJob?.cancel()
        streamJob = null
        driver.close()
        stateFlow.value = ImTransportState.Idle
    }

    private suspend fun streamLoop() {
        var attempt = 0
        while (currentCoroutineContext().isActive) {
            driver.observe(config.s2cRoot.trimStart('/')).collect { node ->
                attempt = 0
                val envelope = node.json?.let(ImEnvelopeCodec::decode) ?: return@collect
                if (envelope.direction != EnvelopeDirection.S2C) return@collect
                if (envelope.toDeviceId.isNotEmpty() && envelope.toDeviceId != config.deviceId) return@collect
                if (envelope.fromDeviceId.isNotEmpty() && envelope.fromDeviceId == config.deviceId) return@collect
                incomingFlow.emit(envelope)
            }
            // The flow completed (server closed / network drop). Reconnect with a
            // bounded exponential backoff; the cursor-based `startAfter` replay is
            // handled by the server, so nothing is lost while we were away.
            attempt++
            val wait = (1_000L shl attempt.coerceAtMost(5)).coerceAtMost(60_000L)
            stateFlow.value = ImTransportState.Reconnecting(attempt, wait, null)
            delay(wait)
        }
    }

    private fun escape(value: String): String = value.replace("\\", "\\\\").replace("\"", "\\\"")
}
