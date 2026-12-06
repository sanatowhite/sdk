package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow

/**
 * A transport carrier: it moves [ImEnvelope]s and control frames only. It never
 * sees plaintext and never holds a `DSK`
 * (docs/im-sdk-architecture.md §4.1, §2.2).
 *
 * v1 implementations: `SlackTransport` (personal private workspace pipeline),
 * `FirebaseTransport` (RTDB relay). A relay implementation can be added later
 * without touching `:core-im` — the host picks one by `@Binds`.
 *
 * `send` success means **the carrier accepted the envelope**, not that the other
 * side has seen it. UI must not paint that as "delivered" (§8.1).
 */
public interface ImTransport {
    public val state: StateFlow<ImTransportState>

    /** Envelopes arriving from the carrier, already decoded but still sealed. */
    public val incoming: Flow<ImEnvelope>

    public suspend fun send(envelope: ImEnvelope): AppResult<Unit>

    /**
     * Acknowledges that everything up to [contiguousSyncSeq] is durably stored.
     *
     * Additive v1 extension over §4.1's SPI: the Firebase transport uses it to
     * advance `/cursors/{uid}/{deviceId}` (which is what lets the server GC
     * acked `s2c`), and the Slack transport ignores it because `conversations.history`
     * paging is already position-based. Defaulted so existing implementations
     * do not break.
     *
     * **Only ever call it with a contiguous watermark** — see
     * `DefaultImClient`'s gap handling (§4.5).
     */
    public suspend fun ack(
        conversationId: String,
        contiguousSyncSeq: Long,
    ): AppResult<Unit> = AppResult.Success(Unit)

    /**
     * Discards the carrier's read position so the next poll starts from "now".
     *
     * Called when the device re-handshakes and gets a new `dskId`: everything older is sealed for a
     * session whose keys are gone, so re-reading it can only produce undecryptable envelopes — on
     * Slack that meant every cold start re-read the whole channel and surfaced a crypto error, and
     * the transport's own cursor never advanced past the dead messages. Whatever the device missed
     * while offline comes back re-wrapped for the current session from the server's sync.
     *
     * Defaulted: position-based transports (Slack) implement it, request/response ones (relay) do not
     * need it.
     */
    public fun resetCursor() {}

    public suspend fun connect()

    public suspend fun close()
}

/** Connection lifecycle, mirroring §4.5's state machine exactly. */
public sealed interface ImTransportState {
    public data object Idle : ImTransportState

    public data object Connecting : ImTransportState

    public data object Connected : ImTransportState

    public data class Reconnecting(
        public val attempt: Int,
        public val delayMillis: Long,
        public val cause: Throwable?,
    ) : ImTransportState

    public data class Failed(
        public val error: ImError,
    ) : ImTransportState
}

/** Public connection state the UI observes (a projection of [ImTransportState] plus the session). */
public sealed interface ImConnectionState {
    public data object Connecting : ImConnectionState

    public data class Connected(
        public val sessionId: String,
    ) : ImConnectionState

    public data class Reconnecting(
        public val attempt: Int,
        public val delayMillis: Long,
    ) : ImConnectionState

    public data class Failed(
        public val error: ImError,
    ) : ImConnectionState
}
