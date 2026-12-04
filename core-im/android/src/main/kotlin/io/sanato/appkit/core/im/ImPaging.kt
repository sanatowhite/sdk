package io.sanato.appkit.core.im

/**
 * Opaque paging cursor.
 *
 * The client must never parse it: the encoding is the server's business and
 * changing it must not be a client release (docs/im-sdk-architecture.md §6.6).
 * For local store paging it is simply the last seen `seq`.
 */
public class ImCursor private constructor(
    public val value: String,
) {
    public companion object {
        public fun of(value: String): ImCursor = ImCursor(value)
    }

    override fun equals(other: Any?): Boolean = other is ImCursor && other.value == value

    override fun hashCode(): Int = value.hashCode()

    override fun toString(): String = "ImCursor($value)"
}

/** One page of results plus the cursor for the next (older) page. */
public class ImPage<T> private constructor(
    public val items: List<T>,
    public val next: ImCursor?,
    public val hasMore: Boolean,
) {
    public companion object {
        public fun <T> of(
            items: List<T>,
            next: ImCursor? = null,
        ): ImPage<T> = ImPage(items, next, hasMore = next != null)
    }

    override fun toString(): String = "ImPage(size=${items.size}, hasMore=$hasMore)"
}

/**
 * Conversation list filter.
 *
 * `channelId == null` means "all bound channels". v1 has exactly one, so this is
 * mostly forward-compatibility for Phase 4 — but the query object exists now so
 * adding a filter is not a signature change.
 */
public class ImConversationQuery private constructor(
    public val channelId: String?,
    public val limit: Int,
) {
    public class Builder {
        private var channelId: String? = null
        private var limit: Int = 50

        public fun setChannelId(value: String?): Builder = apply { channelId = value }

        public fun setLimit(value: Int): Builder = apply { limit = value }

        public fun build(): ImConversationQuery {
            require(limit > 0) { "limit must be positive" }
            return ImConversationQuery(channelId, limit)
        }
    }

    public companion object {
        public fun default(): ImConversationQuery = Builder().build()
    }
}

/** Diagnostic pointer back to the vendor object. Never used for routing/security. */
public class ImChannelRef private constructor(
    public val channelId: String,
    public val externalConversationId: String,
    public val externalMessageId: String?,
    public val externalThreadId: String?,
) {
    public class Builder(
        private val channelId: String,
        private val externalConversationId: String,
    ) {
        private var externalMessageId: String? = null
        private var externalThreadId: String? = null

        public fun setExternalMessageId(value: String?): Builder = apply { externalMessageId = value }

        public fun setExternalThreadId(value: String?): Builder = apply { externalThreadId = value }

        public fun build(): ImChannelRef =
            ImChannelRef(channelId, externalConversationId, externalMessageId, externalThreadId)
    }

    override fun toString(): String = "ImChannelRef($channelId, $externalConversationId, msg=$externalMessageId)"
}

/** Health of a bound channel, as reported by our server (never by the vendor SDK directly). */
public enum class ImChannelHealth {
    Ok,
    Degraded,
    Unavailable,
    Unknown,
}

/** A bound transport/channel with its capability matrix. */
public class ImChannel private constructor(
    public val id: String,
    public val provider: String,
    public val displayName: String?,
    public val capabilities: ImCapabilities,
    public val health: ImChannelHealth,
) {
    public class Builder(
        private val id: String,
        private val provider: String,
        private val capabilities: ImCapabilities,
    ) {
        private var displayName: String? = null
        private var health: ImChannelHealth = ImChannelHealth.Unknown

        public fun setDisplayName(value: String?): Builder = apply { displayName = value }

        public fun setHealth(value: ImChannelHealth): Builder = apply { health = value }

        public fun build(): ImChannel = ImChannel(id, provider, displayName, capabilities, health)
    }

    override fun toString(): String = "ImChannel($id, provider=$provider, health=$health)"
}
