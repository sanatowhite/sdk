package io.sanato.appkit.core.im

/**
 * A stored message. Immutable `class` + [Builder] (ADR 0018): adding a field
 * later must not change the constructor descriptor, `copy()` or the Java
 * getters `apiCheck` snapshots.
 *
 * `seq` is the server's per-conversation monotonic message sequence and is only
 * for sync/dedupe — **never** for display ordering (Slack history backfill can
 * arrive late). Display order uses `sentAtMillis`
 * (docs/im-sdk-architecture.md §4.5, §6.7).
 *
 * `seq == UNKNOWN_SEQ` for a message that is still only local (queued or just
 * accepted by the server, before the `s2c` echo carries the real number).
 */
public class ImMessage private constructor(
    public val id: String,
    public val clientMessageId: String,
    public val conversationId: String,
    public val seq: Long,
    public val sender: ImSender,
    public val direction: ImDirection,
    public val content: ImContent,
    public val status: ImDeliveryStatus,
    public val sentAtMillis: Long,
    public val editedAtMillis: Long?,
    public val deletedAtMillis: Long?,
    public val replyTo: String?,
    public val threadId: String?,
    public val channelRef: ImChannelRef?,
    public val editVersion: Int,
    public val attachmentManifestHash: String?,
) {
    public val isDeleted: Boolean get() = deletedAtMillis != null

    public val isEdited: Boolean get() = editedAtMillis != null

    public class Builder(
        private val id: String,
        private val clientMessageId: String,
        private val conversationId: String,
        private val sender: ImSender,
        private val content: ImContent,
    ) {
        private var seq: Long = ImMessage.UNKNOWN_SEQ
        private var direction: ImDirection = ImDirection.Outgoing
        private var status: ImDeliveryStatus = ImDeliveryStatus.Draft
        private var sentAtMillis: Long = 0L
        private var editedAtMillis: Long? = null
        private var deletedAtMillis: Long? = null
        private var replyTo: String? = null
        private var threadId: String? = null
        private var channelRef: ImChannelRef? = null
        private var editVersion: Int = 0
        private var attachmentManifestHash: String? = null

        public fun setSeq(value: Long): Builder = apply { seq = value }

        public fun setDirection(value: ImDirection): Builder = apply { direction = value }

        public fun setStatus(value: ImDeliveryStatus): Builder = apply { status = value }

        public fun setSentAtMillis(value: Long): Builder = apply { sentAtMillis = value }

        public fun setEditedAtMillis(value: Long?): Builder = apply { editedAtMillis = value }

        public fun setDeletedAtMillis(value: Long?): Builder = apply { deletedAtMillis = value }

        public fun setReplyTo(value: String?): Builder = apply { replyTo = value }

        public fun setThreadId(value: String?): Builder = apply { threadId = value }

        public fun setChannelRef(value: ImChannelRef?): Builder = apply { channelRef = value }

        public fun setEditVersion(value: Int): Builder = apply { editVersion = value }

        public fun setAttachmentManifestHash(value: String?): Builder = apply { attachmentManifestHash = value }

        public fun build(): ImMessage =
            ImMessage(
                id = id,
                clientMessageId = clientMessageId,
                conversationId = conversationId,
                seq = seq,
                sender = sender,
                direction = direction,
                content = content,
                status = status,
                sentAtMillis = sentAtMillis,
                editedAtMillis = editedAtMillis,
                deletedAtMillis = deletedAtMillis,
                replyTo = replyTo,
                threadId = threadId,
                channelRef = channelRef,
                editVersion = editVersion,
                attachmentManifestHash = attachmentManifestHash,
            )
    }

    /** Copy-on-write helper for the engine; keeps the Builder API as the only constructor. */
    public fun copy(
        status: ImDeliveryStatus = this.status,
        seq: Long = this.seq,
        content: ImContent = this.content,
        editedAtMillis: Long? = this.editedAtMillis,
        deletedAtMillis: Long? = this.deletedAtMillis,
        id: String = this.id,
        editVersion: Int = this.editVersion,
        attachmentManifestHash: String? = this.attachmentManifestHash,
    ): ImMessage =
        Builder(id, clientMessageId, conversationId, sender, content)
            .setSeq(seq)
            .setDirection(direction)
            .setStatus(status)
            .setSentAtMillis(sentAtMillis)
            .setEditedAtMillis(editedAtMillis)
            .setDeletedAtMillis(deletedAtMillis)
            .setReplyTo(replyTo)
            .setThreadId(threadId)
            .setChannelRef(channelRef)
            .setEditVersion(editVersion)
            .setAttachmentManifestHash(attachmentManifestHash)
            .build()

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ImMessage) return false
        return id == other.id &&
            clientMessageId == other.clientMessageId &&
            conversationId == other.conversationId &&
            seq == other.seq &&
            sender == other.sender &&
            direction == other.direction &&
            content == other.content &&
            status == other.status &&
            sentAtMillis == other.sentAtMillis &&
            editedAtMillis == other.editedAtMillis &&
            deletedAtMillis == other.deletedAtMillis &&
            replyTo == other.replyTo &&
            threadId == other.threadId &&
            editVersion == other.editVersion &&
            attachmentManifestHash == other.attachmentManifestHash
    }

    override fun hashCode(): Int {
        var result = id.hashCode()
        result = 31 * result + clientMessageId.hashCode()
        result = 31 * result + conversationId.hashCode()
        result = 31 * result + seq.hashCode()
        result = 31 * result + content.hashCode()
        result = 31 * result + status.hashCode()
        result = 31 * result + sentAtMillis.hashCode()
        result = 31 * result + editVersion
        return result
    }

    override fun toString(): String =
        "ImMessage(id=$id, cid=$conversationId, seq=$seq, status=$status, type=${content::class.simpleName})"

    public companion object {
        /** `seq` for a message the server has not numbered yet. */
        public const val UNKNOWN_SEQ: Long = -1L
    }
}

/** One-line preview shown in a conversation list. */
public class ImMessagePreview private constructor(
    public val messageId: String,
    public val senderUserId: String,
    public val preview: String,
    public val sentAtMillis: Long,
) {
    public class Builder(
        private val messageId: String,
        private val senderUserId: String,
        private val preview: String,
        private val sentAtMillis: Long,
    ) {
        public fun build(): ImMessagePreview = ImMessagePreview(messageId, senderUserId, preview, sentAtMillis)
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ImMessagePreview) return false
        return messageId == other.messageId &&
            senderUserId == other.senderUserId &&
            preview == other.preview &&
            sentAtMillis == other.sentAtMillis
    }

    override fun hashCode(): Int {
        var result = messageId.hashCode()
        result = 31 * result + senderUserId.hashCode()
        result = 31 * result + preview.hashCode()
        result = 31 * result + sentAtMillis.hashCode()
        return result
    }

    override fun toString(): String = "ImMessagePreview($messageId, $preview)"
}
