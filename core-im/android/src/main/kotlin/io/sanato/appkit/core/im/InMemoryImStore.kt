package io.sanato.appkit.core.im

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * The v1 store: process-memory only, reset on cold start.
 *
 * Honest about its limits (docs/im-sdk-architecture.md §4.7): it is the right
 * default for previews, the demo and tests, and it keeps the engine
 * deterministic. It is **not** offline-capable — after a process death the app
 * re-syncs from the carrier/server. A production host swaps in an `LSK`-encrypted
 * implementation; `DSK` must never be used for local encryption.
 */
public class InMemoryImStore : ImStore {
    private val mutex = Mutex()

    private val conversations = LinkedHashMap<String, ImConversation>()
    private val messages = LinkedHashMap<String, ImMessage>()
    private val messageIdByClientId = HashMap<String, String>()
    private val outbox = LinkedHashMap<String, ImDraft>()
    private val failed = LinkedHashMap<String, Pair<ImDraft, ImError>>()
    private val contiguous = HashMap<String, Long>()
    private val highestSeq = HashMap<String, Long>()

    override suspend fun upsertConversations(items: List<ImConversation>) =
        mutex.withLock {
            items.forEach { conversations[it.id] = it }
        }

    override suspend fun conversations(): List<ImConversation> =
        mutex.withLock { conversations.values.sortedByDescending { it.updatedAtMillis } }

    override suspend fun conversation(id: String): ImConversation? = mutex.withLock { conversations[id] }

    override suspend fun upsertMessages(items: List<ImMessage>) =
        mutex.withLock {
            items.forEach { message ->
                // A local optimistic row (`local:<cmid>`) is replaced by the server's
                // row with the real id — the clientMessageId is the stable key.
                messageIdByClientId[message.clientMessageId]
                    ?.takeIf { it != message.id }
                    ?.let(messages::remove)
                messages[message.id] = message
                messageIdByClientId[message.clientMessageId] = message.id
                val seq = message.seq
                if (seq > (highestSeq[message.conversationId] ?: 0L)) {
                    highestSeq[message.conversationId] = seq
                }
            }
        }

    override suspend fun messages(
        conversationId: String,
        beforeSeq: Long?,
        limit: Int,
    ): List<ImMessage> =
        mutex.withLock {
            val base =
                messages.values
                    .asSequence()
                    .filter { it.conversationId == conversationId }
            val ordered =
                if (beforeSeq == null) {
                    // Display order uses sentAtMillis, not seq, so freshly-queued
                    // local messages (seq == UNKNOWN_SEQ) appear at the top.
                    base.sortedWith(
                        compareByDescending<ImMessage> { it.sentAtMillis }
                            .thenByDescending { it.seq }
                            .thenByDescending { it.clientMessageId },
                    )
                } else {
                    base
                        .filter { it.seq in 0 until beforeSeq }
                        .sortedByDescending { it.seq }
                }
            ordered.take(limit).toList()
        }

    override suspend fun messageByClientId(clientMessageId: String): ImMessage? =
        mutex.withLock { messageIdByClientId[clientMessageId]?.let(messages::get) }

    override suspend fun messageById(messageId: String): ImMessage? = mutex.withLock { messages[messageId] }

    override suspend fun lastSyncSeq(conversationId: String): Long = mutex.withLock { contiguous[conversationId] ?: 0L }

    override suspend fun contiguousSyncSeq(conversationId: String): Long =
        mutex.withLock { contiguous[conversationId] ?: 0L }

    override suspend fun setContiguousSyncSeq(
        conversationId: String,
        syncSeq: Long,
    ) = mutex.withLock {
        val current = contiguous[conversationId] ?: 0L
        if (syncSeq > current) contiguous[conversationId] = syncSeq
    }

    override suspend fun enqueue(draft: ImDraft) =
        mutex.withLock {
            failed.remove(draft.clientMessageId)
            outbox[draft.clientMessageId] = draft
        }

    override suspend fun pendingOutbox(limit: Int): List<ImDraft> = mutex.withLock { outbox.values.take(limit) }

    override suspend fun markSending(clientMessageId: String) {
        mutex.withLock {
            // The status lives on the persisted message, not on the draft. Nothing
            // to mutate here beyond making sure the draft is still queued.
            outbox[clientMessageId]?.let { outbox[clientMessageId] = it }
        }
    }

    override suspend fun markSent(
        clientMessageId: String,
        message: ImMessage,
    ) = mutex.withLock {
        outbox.remove(clientMessageId)
        failed.remove(clientMessageId)
        messageIdByClientId[message.clientMessageId]
            ?.takeIf { it != message.id }
            ?.let(messages::remove)
        messages[message.id] = message
        messageIdByClientId[message.clientMessageId] = message.id
        if (message.seq > (highestSeq[message.conversationId] ?: 0L)) {
            highestSeq[message.conversationId] = message.seq
        }
    }

    override suspend fun markFailed(
        clientMessageId: String,
        error: ImError,
    ) = mutex.withLock {
        val draft = outbox.remove(clientMessageId) ?: failed[clientMessageId]?.first
        if (draft != null) failed[clientMessageId] = draft to error
    }

    override suspend fun failedOutbox(): List<Pair<ImDraft, ImError>> = mutex.withLock { failed.values.toList() }

    override suspend fun removeDraft(clientMessageId: String) {
        mutex.withLock {
            outbox.remove(clientMessageId)
            failed.remove(clientMessageId)
        }
    }

    override suspend fun clear() =
        mutex.withLock {
            conversations.clear()
            messages.clear()
            messageIdByClientId.clear()
            outbox.clear()
            failed.clear()
            contiguous.clear()
            highestSeq.clear()
        }

    /** Test/diagnostic accessor: the draft the engine gave up on, if any. */
    public suspend fun failedDraft(clientMessageId: String): Pair<ImDraft, ImError>? =
        mutex.withLock { failed[clientMessageId] }
}
