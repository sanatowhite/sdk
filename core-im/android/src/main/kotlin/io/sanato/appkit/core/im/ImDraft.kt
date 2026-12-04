package io.sanato.appkit.core.im

/**
 * A message the user asked to send, before it exists on the server.
 *
 * [clientMessageId] is the end-to-end idempotency key and must survive retries
 * **unchanged** (docs/im-sdk-architecture.md §6.7). Generating a new one on
 * retry is the single most common way to produce duplicate messages.
 *
 * [sentAtMillis] is the user's local wall clock at compose time. It is inside
 * the AAD, so the server and the receiving device authenticate it — but it is
 * not trusted for ordering across devices, only as a display hint.
 */
public class ImDraft private constructor(
    public val clientMessageId: String,
    public val conversationId: String,
    public val content: ImContent,
    public val sentAtMillis: Long,
    public val replyTo: String?,
    public val threadId: String?,
    public val editTargetMessageId: String?,
    public val editVersion: Int,
    public val attachmentManifestHash: String?,
) {
    public class Builder(
        private val clientMessageId: String,
        private val conversationId: String,
        private val content: ImContent,
        private val sentAtMillis: Long,
    ) {
        private var replyTo: String? = null
        private var threadId: String? = null
        private var editTargetMessageId: String? = null
        private var editVersion: Int = 0
        private var attachmentManifestHash: String? = null

        public fun setReplyTo(messageId: String?): Builder = apply { replyTo = messageId }

        public fun setThreadId(value: String?): Builder = apply { threadId = value }

        public fun setEditTarget(
            messageId: String?,
            version: Int,
        ): Builder =
            apply {
                editTargetMessageId = messageId
                editVersion = version
            }

        public fun setAttachmentManifestHash(value: String?): Builder = apply { attachmentManifestHash = value }

        public fun build(): ImDraft {
            require(clientMessageId.isNotEmpty()) { "clientMessageId must not be empty" }
            require(conversationId.isNotEmpty()) { "conversationId must not be empty" }
            require(editVersion >= 0) { "editVersion must not be negative" }
            return ImDraft(
                clientMessageId = clientMessageId,
                conversationId = conversationId,
                content = content,
                sentAtMillis = sentAtMillis,
                replyTo = replyTo,
                threadId = threadId,
                editTargetMessageId = editTargetMessageId,
                editVersion = editVersion,
                attachmentManifestHash = attachmentManifestHash,
            )
        }
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ImDraft) return false
        return clientMessageId == other.clientMessageId &&
            conversationId == other.conversationId &&
            content == other.content &&
            sentAtMillis == other.sentAtMillis &&
            replyTo == other.replyTo &&
            threadId == other.threadId &&
            editTargetMessageId == other.editTargetMessageId &&
            editVersion == other.editVersion &&
            attachmentManifestHash == other.attachmentManifestHash
    }

    override fun hashCode(): Int {
        var result = clientMessageId.hashCode()
        result = 31 * result + conversationId.hashCode()
        result = 31 * result + sentAtMillis.hashCode()
        result = 31 * result + editVersion
        return result
    }

    override fun toString(): String =
        "ImDraft(cmid=$clientMessageId, cid=$conversationId, type=${content::class.simpleName})"
}
