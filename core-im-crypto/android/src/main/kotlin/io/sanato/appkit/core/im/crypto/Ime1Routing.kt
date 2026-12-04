package io.sanato.appkit.core.im.crypto

/**
 * The routing fields that are authenticated as `IME1` content AAD.
 *
 * These are exactly the fields the outer wire JSON must carry verbatim
 * (docs/im-sdk-architecture.md §5.5). `messageId`/`seq`/`syncSeq`/`server_ts`
 * are **not** here on purpose: the server assigns them after decryption, so
 * they cannot be authenticated by the sender. That is a stated trust boundary,
 * not an oversight.
 *
 * Immutable `class` + [Builder], not a `data class` — adding a field must not
 * change the constructor descriptor or `copy()` (ADR 0018 / apiCheck).
 */
public class Ime1Routing private constructor(
    public val conversationId: String,
    public val clientMessageId: String,
    public val senderUserId: String,
    public val senderDeviceId: String,
    public val clientSentAtMillis: Long,
    public val contentType: Ime1ContentType,
    public val origin: Boolean,
    public val replyToMessageId: String?,
    public val threadId: String?,
    public val editTargetMessageId: String?,
    public val editVersion: Int,
    public val attachmentManifestHash: String?,
) {
    /** The `flags` byte that goes into the sealed header and is covered by the AAD. */
    public val flagsBits: Int
        get() {
            var value = 0
            if (editTargetMessageId != null || editVersion > 0) value = value or Ime1Header.FLAG_EDIT
            if (attachmentManifestHash != null) value = value or Ime1Header.FLAG_ATTACHMENT
            if (origin) value = value or Ime1Header.FLAG_ORIGIN
            return value
        }

    public class Builder(
        private val conversationId: String,
        private val clientMessageId: String,
        private val senderUserId: String,
        private val clientSentAtMillis: Long,
    ) {
        private var senderDeviceId: String = ""
        private var contentType: Ime1ContentType = Ime1ContentType.TEXT
        private var origin: Boolean = false
        private var replyToMessageId: String? = null
        private var threadId: String? = null
        private var editTargetMessageId: String? = null
        private var editVersion: Int = 0
        private var attachmentManifestHash: String? = null

        /**
         * Empty for `origin = true` (server/external-channel messages): the
         * sender device is deliberately *not* part of AAD there, because the
         * same payload is fanned out to devices whose `deviceId` differs from
         * the producer's (docs/im-server-interaction.md §3.1).
         */
        public fun setSenderDeviceId(deviceId: String): Builder = apply { senderDeviceId = deviceId }

        public fun setContentType(type: Ime1ContentType): Builder = apply { contentType = type }

        public fun setOrigin(serverOrigin: Boolean): Builder = apply { origin = serverOrigin }

        public fun setReplyToMessageId(messageId: String?): Builder = apply { replyToMessageId = messageId }

        public fun setThreadId(value: String?): Builder = apply { threadId = value }

        public fun setEditTargetMessageId(messageId: String?): Builder = apply { editTargetMessageId = messageId }

        public fun setEditVersion(version: Int): Builder = apply { editVersion = version }

        public fun setAttachmentManifestHash(hash: String?): Builder = apply { attachmentManifestHash = hash }

        public fun build(): Ime1Routing {
            require(conversationId.isNotEmpty()) { "conversationId must not be empty" }
            require(clientMessageId.isNotEmpty()) { "clientMessageId must not be empty" }
            require(editVersion >= 0) { "editVersion must not be negative" }
            require(!(origin && senderDeviceId.isNotEmpty())) {
                "origin=true messages must not carry senderDeviceId (AAD compatibility across devices)"
            }
            require(editTargetMessageId == null || editVersion > 0) {
                "an edit must bump editVersion > 0"
            }
            return Ime1Routing(
                conversationId = conversationId,
                clientMessageId = clientMessageId,
                senderUserId = senderUserId,
                senderDeviceId = senderDeviceId,
                clientSentAtMillis = clientSentAtMillis,
                contentType = contentType,
                origin = origin,
                replyToMessageId = replyToMessageId,
                threadId = threadId,
                editTargetMessageId = editTargetMessageId,
                editVersion = editVersion,
                attachmentManifestHash = attachmentManifestHash,
            )
        }
    }
}
