package io.sanato.appkit.core.im

/**
 * Local persistence seam — the single source of truth the UI observes
 * (docs/im-sdk-architecture.md §4.7).
 *
 * v1 ships [InMemoryImStore] only. A production host implements this on top of
 * its own encrypted database (or waits for the optional `:im-store-sqlite`);
 * **the local cache must be encrypted with `LSK` (Keystore/Keychain), never
 * `DSK`** — `DSK` dies with the process and a cache sealed with it is unreadable
 * after a cold start (review finding S7).
 *
 * Every method must be safe to call from any thread and must not block the main
 * thread; implementations do their I/O on their own dispatcher.
 */
public interface ImStore {
    public suspend fun upsertConversations(items: List<ImConversation>)

    public suspend fun conversations(): List<ImConversation>

    public suspend fun conversation(id: String): ImConversation?

    public suspend fun upsertMessages(items: List<ImMessage>)

    /** Newest first, strictly older than [beforeSeq] when it is non-null. */
    public suspend fun messages(
        conversationId: String,
        beforeSeq: Long?,
        limit: Int,
    ): List<ImMessage>

    public suspend fun messageByClientId(clientMessageId: String): ImMessage?

    public suspend fun messageById(messageId: String): ImMessage?

    /**
     * Re-keys everything stored under [from] as [to].
     *
     * Exists for one migration: the conversation id used to encode the carrier (`slack:team:chan`),
     * and became `dm:<hostId>:<deviceId>`. Without this, an upgraded install would show an empty
     * conversation — the messages are still on disk, just under the old key.
     */
    public suspend fun migrateConversation(from: String, to: String) {}

    public suspend fun lastSyncSeq(conversationId: String): Long

    /** Highest *contiguous* sync sequence actually persisted — what may be acked. */
    public suspend fun contiguousSyncSeq(conversationId: String): Long

    public suspend fun setContiguousSyncSeq(
        conversationId: String,
        syncSeq: Long,
    )

    public suspend fun enqueue(draft: ImDraft)

    public suspend fun pendingOutbox(limit: Int): List<ImDraft>

    public suspend fun markSending(clientMessageId: String)

    public suspend fun markSent(
        clientMessageId: String,
        message: ImMessage,
    )

    public suspend fun markFailed(
        clientMessageId: String,
        error: ImError,
    )

    /** Drafts that hit a fatal error. Never auto-retried — the user decides (§4.5). */
    public suspend fun failedOutbox(): List<Pair<ImDraft, ImError>>

    /** Drops a failed draft the user has given up on. */
    public suspend fun removeDraft(clientMessageId: String)

    /**
     * Sign-out / device-revoked wipe. Implementations must also destroy the
     * `LSK` key alias (cryptographic erase), not just delete rows.
     */
    public suspend fun clear()
}
