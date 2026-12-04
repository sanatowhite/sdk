package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * The transport-agnostic client contract (docs/im-sdk-architecture.md §4.1).
 *
 * Contract notes that are easy to get wrong:
 * - [send] returning `Success` means **"accepted into the local outbox"**, not
 *   "delivered". Real delivery state arrives through the store / [events].
 * - [conversations] and [messages] are store-backed `Flow`s (single source of
 *   truth). They never hit the network per collect.
 * - [events] is transient-only: a slow collector cannot lose a message.
 */
public interface ImClient {
    public val connection: StateFlow<ImConnectionState>

    public val events: SharedFlow<ImEvent>

    public val channels: StateFlow<List<ImChannel>>

    public fun conversations(query: ImConversationQuery = ImConversationQuery.default()): Flow<List<ImConversation>>

    public fun messages(
        conversationId: String,
        limit: Int = 50,
    ): Flow<List<ImMessage>>

    public suspend fun history(
        conversationId: String,
        before: ImCursor? = null,
        limit: Int = 50,
    ): AppResult<ImPage<ImMessage>>

    public suspend fun send(draft: ImDraft): AppResult<ImMessage>

    public suspend fun retry(clientMessageId: String): AppResult<ImMessage>

    public suspend fun markRead(
        conversationId: String,
        upToSeq: Long,
    ): AppResult<Unit>

    public suspend fun setTyping(
        conversationId: String,
        typing: Boolean,
    )

    public suspend fun update(
        messageId: String,
        content: ImContent,
    ): AppResult<ImMessage>

    public suspend fun delete(messageId: String): AppResult<Unit>

    /** Opens the session (handshake if needed) and starts the receive/outbox workers. */
    public suspend fun connect(): AppResult<Unit>

    /** Drops gap state and reconnects; the transport backfills from its own cursor. */
    public suspend fun resync()

    /** Non-suspending by design — a sign-out must not block the main thread (§9.2). */
    public fun close()
}

/** Identity + channel the engine is bound to. Immutable. */
public class ImClientContext private constructor(
    public val deviceId: String,
    public val userId: String,
    public val channel: ImChannel,
) {
    public class Builder(
        private val deviceId: String,
        private val userId: String,
        private val channel: ImChannel,
    ) {
        public fun build(): ImClientContext {
            require(deviceId.isNotEmpty()) { "deviceId must not be empty" }
            require(userId.isNotEmpty()) { "userId must not be empty" }
            return ImClientContext(deviceId, userId, channel)
        }
    }

    override fun toString(): String = "ImClientContext(deviceId=$deviceId, userId=$userId, channel=${channel.id})"
}
