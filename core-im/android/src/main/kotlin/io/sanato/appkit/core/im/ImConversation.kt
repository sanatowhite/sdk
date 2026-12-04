package io.sanato.appkit.core.im

/**
 * A conversation. In v1 this is always [ImConversationKind.Direct].
 *
 * [id] is the **canonical** id and is part of `IME1`'s AAD, so it must be
 * computable by both sides without any server round-trip
 * (docs/im-sdk-architecture.md §7.2):
 * - Slack transport: `slack:<teamId>:<channelId>` (no thread in v1).
 * - Firebase transport: `fb:<userId>:main` for v1 single-user 1:1 (or server-issued `fb:<convId>`).
 *
 * Never put a per-device `uid` or a `deviceId` in here — a reinstall would
 * change it and the two sides' AAD would stop matching.
 */
public class ImConversation private constructor(
    public val id: String,
    public val channelId: String,
    public val kind: ImConversationKind,
    public val title: String?,
    public val participantIds: List<String>,
    public val lastMessage: ImMessagePreview?,
    public val unreadCount: Int,
    public val lastSeq: Long,
    public val capabilities: ImCapabilities,
    public val updatedAtMillis: Long,
) {
    public class Builder(
        private val id: String,
        private val channelId: String,
        private val capabilities: ImCapabilities,
    ) {
        private var kind: ImConversationKind = ImConversationKind.Direct
        private var title: String? = null
        private var participantIds: List<String> = emptyList()
        private var lastMessage: ImMessagePreview? = null
        private var unreadCount: Int = 0
        private var lastSeq: Long = 0L
        private var updatedAtMillis: Long = 0L

        public fun setKind(value: ImConversationKind): Builder = apply { kind = value }

        public fun setTitle(value: String?): Builder = apply { title = value }

        public fun setParticipantIds(value: List<String>): Builder = apply { participantIds = value }

        public fun setLastMessage(value: ImMessagePreview?): Builder = apply { lastMessage = value }

        public fun setUnreadCount(value: Int): Builder = apply { unreadCount = value }

        public fun setLastSeq(value: Long): Builder = apply { lastSeq = value }

        public fun setUpdatedAtMillis(value: Long): Builder = apply { updatedAtMillis = value }

        public fun build(): ImConversation {
            require(id.isNotEmpty()) { "conversation id must not be empty" }
            require(channelId.isNotEmpty()) { "channelId must not be empty (every conversation belongs to a channel)" }
            return ImConversation(
                id = id,
                channelId = channelId,
                kind = kind,
                title = title,
                participantIds = participantIds,
                lastMessage = lastMessage,
                unreadCount = unreadCount,
                lastSeq = lastSeq,
                capabilities = capabilities,
                updatedAtMillis = updatedAtMillis,
            )
        }
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ImConversation) return false
        return id == other.id &&
            channelId == other.channelId &&
            kind == other.kind &&
            title == other.title &&
            participantIds == other.participantIds &&
            lastMessage == other.lastMessage &&
            lastSeq == other.lastSeq &&
            unreadCount == other.unreadCount &&
            updatedAtMillis == other.updatedAtMillis
    }

    override fun hashCode(): Int {
        var result = id.hashCode()
        result = 31 * result + channelId.hashCode()
        result = 31 * result + (title?.hashCode() ?: 0)
        result = 31 * result + (lastMessage?.hashCode() ?: 0)
        result = 31 * result + lastSeq.hashCode()
        result = 31 * result + unreadCount
        return result
    }

    override fun toString(): String = "ImConversation($id, channel=$channelId, kind=$kind, lastSeq=$lastSeq)"
}
