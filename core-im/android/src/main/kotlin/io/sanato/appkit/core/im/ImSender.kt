package io.sanato.appkit.core.im

/**
 * Who sent a message.
 *
 * [isExternal] is true for "shadow users" — Slack/WhatsApp/Feishu participants
 * that have no account on our side yet. The UI renders them with the vendor
 * display name/avatar and an "external" badge; we never pretend they are us
 * (docs/im-server-interaction.md §3.5.2).
 */
public class ImSender private constructor(
    public val userId: String,
    public val deviceId: String?,
    public val displayName: String?,
    public val avatarUrl: String?,
    public val isExternal: Boolean,
) {
    public class Builder(
        private val userId: String,
    ) {
        private var deviceId: String? = null
        private var displayName: String? = null
        private var avatarUrl: String? = null
        private var isExternal: Boolean = false

        public fun setDeviceId(value: String?): Builder = apply { deviceId = value }

        public fun setDisplayName(value: String?): Builder = apply { displayName = value }

        public fun setAvatarUrl(value: String?): Builder = apply { avatarUrl = value }

        public fun setExternal(value: Boolean): Builder = apply { isExternal = value }

        public fun build(): ImSender = ImSender(userId, deviceId, displayName, avatarUrl, isExternal)
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ImSender) return false
        return userId == other.userId &&
            deviceId == other.deviceId &&
            displayName == other.displayName &&
            avatarUrl == other.avatarUrl &&
            isExternal == other.isExternal
    }

    override fun hashCode(): Int {
        var result = userId.hashCode()
        result = 31 * result + (deviceId?.hashCode() ?: 0)
        result = 31 * result + (displayName?.hashCode() ?: 0)
        result = 31 * result + (avatarUrl?.hashCode() ?: 0)
        result = 31 * result + isExternal.hashCode()
        return result
    }

    override fun toString(): String = "ImSender(userId=$userId, deviceId=$deviceId, external=$isExternal)"
}
