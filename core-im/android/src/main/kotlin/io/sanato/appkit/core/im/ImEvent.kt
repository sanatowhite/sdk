package io.sanato.appkit.core.im

/**
 * Transient, non-persistent signals.
 *
 * Message state itself is observed through `ImClient.messages()` /
 * `conversations()` (store-backed), **not** through this flow: a slow UI
 * consumer must never be able to drop a message
 * (docs/im-sdk-architecture.md §4.6).
 */
public sealed interface ImEvent {
    public class MessageReceived(
        public val message: ImMessage,
    ) : ImEvent

    public class MessageUpdated(
        public val message: ImMessage,
    ) : ImEvent

    public class MessageDeleted(
        public val conversationId: String,
        public val messageId: String,
    ) : ImEvent

    public class Typing(
        public val conversationId: String,
        public val userId: String,
        public val typing: Boolean,
    ) : ImEvent

    public class ChannelStatus(
        public val channelId: String,
        public val status: String,
        public val retryAfterMillis: Long? = null,
    ) : ImEvent

    /**
     * A `syncSeq` hole: the envelope was stored but not acked. The server will
     * keep the missing event until the client re-syncs (§4.5 rule "only ack the
     * contiguous highest watermark").
     */
    public class GapDetected(
        public val conversationId: String,
        public val expectedSyncSeq: Long,
        public val receivedSyncSeq: Long,
    ) : ImEvent

    /** A non-fatal failure worth surfacing (e.g. one message failed to decrypt). */
    public class Warning(
        public val error: ImError,
    ) : ImEvent
}
