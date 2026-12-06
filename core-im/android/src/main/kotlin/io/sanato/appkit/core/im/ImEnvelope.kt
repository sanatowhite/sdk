package io.sanato.appkit.core.im

import io.sanato.appkit.core.im.crypto.Ime1Direction

/**
 * A transport envelope: the outer, **plaintext** routing JSON plus the opaque
 * `IME1` bytes. This is the only thing a transport ever sees — no plaintext, no
 * keys (docs/im-sdk-architecture.md §4.1).
 *
 * Field names mirror the normative wire schema in
 * `docs/im-server-interaction.md` §3.1 exactly; [ImEnvelopeCodec] is the single
 * place that maps between the two.
 *
 * `id`/`seq`/`syncSeq`/`serverTs` are assigned by the server and are therefore
 * **not** authenticated by the sender (they do not exist yet when it seals).
 * Treat them as routing/ordering hints only (docs §5.5 trust boundary).
 */
public class ImEnvelope private constructor(
    public val version: Int,
    public val direction: EnvelopeDirection,
    public val id: String?,
    public val conversationId: String,
    public val clientMessageId: String,
    public val fromUserId: String,
    public val fromDeviceId: String,
    public val toDeviceId: String,
    public val origin: ImOrigin,
    public val seq: Long,
    public val syncSeq: Long,
    public val clientSentAtMillis: Long,
    public val serverTs: Long,
    public val contentType: String,
    public val replyTo: String?,
    public val threadId: String?,
    public val editTargetId: String?,
    public val editVersion: Int,
    public val attachmentManifestHash: String?,
    public val sealed: ByteArray,
    /**
     * Ask the hub to confirm acceptance with a `receipt` message.
     *
     * Outside the AAD on purpose: it is a delivery hint, not content. Clients that do not set it keep
     * the plain "one message in, one row out" behaviour, which is what every non-UI caller wants.
     */
    public val wantReceipt: Boolean = false,
) {
    /** The direction of the CEK wrap, derived from [direction] — not a separate field. */
    public val wrapDirection: Ime1Direction
        get() = if (direction == EnvelopeDirection.C2S) Ime1Direction.C2S else Ime1Direction.S2C

    public class Builder(
        private val conversationId: String,
        private val clientMessageId: String,
        private val sealed: ByteArray,
    ) {
        private var version: Int = 1
        private var direction: EnvelopeDirection = EnvelopeDirection.C2S
        private var id: String? = null
        private var fromUserId: String = ""
        private var fromDeviceId: String = ""
        private var toDeviceId: String = ""
        private var origin: ImOrigin = ImOrigin.Client
        private var seq: Long = ImMessage.UNKNOWN_SEQ
        private var syncSeq: Long = ImMessage.UNKNOWN_SEQ
        private var clientSentAtMillis: Long = 0L
        private var serverTs: Long = 0L
        private var contentType: String = "text"
        private var replyTo: String? = null
        private var threadId: String? = null
        private var editTargetId: String? = null
        private var editVersion: Int = 0
        private var attachmentManifestHash: String? = null
        private var wantReceipt: Boolean = false

        public fun setDirection(value: EnvelopeDirection): Builder = apply { direction = value }

        public fun setId(value: String?): Builder = apply { id = value }

        public fun setFrom(
            userId: String,
            deviceId: String,
        ): Builder =
            apply {
                fromUserId = userId
                fromDeviceId = deviceId
            }

        public fun setToDeviceId(value: String): Builder = apply { toDeviceId = value }

        public fun setOrigin(value: ImOrigin): Builder = apply { origin = value }

        public fun setSeq(value: Long): Builder = apply { seq = value }

        public fun setSyncSeq(value: Long): Builder = apply { syncSeq = value }

        public fun setClientSentAtMillis(value: Long): Builder = apply { clientSentAtMillis = value }

        public fun setServerTs(value: Long): Builder = apply { serverTs = value }

        public fun setContentType(value: String): Builder = apply { contentType = value }

        public fun setReplyTo(value: String?): Builder = apply { replyTo = value }

        public fun setThreadId(value: String?): Builder = apply { threadId = value }

        public fun setEditTargetId(value: String?): Builder = apply { editTargetId = value }

        public fun setEditVersion(value: Int): Builder = apply { editVersion = value }

        public fun setAttachmentManifestHash(value: String?): Builder = apply { attachmentManifestHash = value }

        public fun setWantReceipt(value: Boolean): Builder = apply { wantReceipt = value }

        public fun build(): ImEnvelope {
            require(conversationId.isNotEmpty()) { "conversationId must not be empty" }
            require(clientMessageId.isNotEmpty()) { "clientMessageId must not be empty" }
            require(sealed.isNotEmpty()) { "sealed payload must not be empty" }
            require(version > 0) { "version must be positive" }
            require(editVersion >= 0) { "editVersion must not be negative" }
            require(!(origin == ImOrigin.Server && fromDeviceId.isNotEmpty())) {
                "origin=server envelopes must have an empty from.did (AAD compatibility)"
            }
            return ImEnvelope(
                version = version,
                direction = direction,
                id = id,
                conversationId = conversationId,
                clientMessageId = clientMessageId,
                fromUserId = fromUserId,
                fromDeviceId = fromDeviceId,
                toDeviceId = toDeviceId,
                origin = origin,
                seq = seq,
                syncSeq = syncSeq,
                clientSentAtMillis = clientSentAtMillis,
                serverTs = serverTs,
                contentType = contentType,
                replyTo = replyTo,
                threadId = threadId,
                editTargetId = editTargetId,
                editVersion = editVersion,
                attachmentManifestHash = attachmentManifestHash,
                sealed = sealed,
                wantReceipt = wantReceipt,
            )
        }
    }

    override fun toString(): String =
        "ImEnvelope(v=$version, dir=$direction, cid=$conversationId, cmid=$clientMessageId, " +
            "from=$fromUserId/$fromDeviceId, to=$toDeviceId, seq=$seq, syncSeq=$syncSeq, sealed=${sealed.size}B)"
}

/** `dir` on the wire: `"c2s"` / `"s2c"`. The only routing/collision filter v1 uses. */
public enum class EnvelopeDirection(
    public val wireValue: String,
) {
    /** app → server. */
    C2S("c2s"),

    /** server → app. */
    S2C("s2c"),
    ;

    public companion object {
        public fun fromWire(value: String?): EnvelopeDirection? = entries.firstOrNull { it.wireValue == value }
    }
}
