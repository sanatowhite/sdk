package io.sanato.appkit.core.im.crypto

/**
 * Byte-exact `AAD` / `AAD_wrap` builders (normative, docs/im-sdk-architecture.md §5.5).
 *
 * Kept `internal` on purpose: the public surface is [Ime1Routing] and
 * [Ime1Codec]; an AAD builder in the API would be one more thing a server
 * implementation could get subtly wrong while still compiling.
 */
internal object Ime1Aad {
    private val CONTENT_PREFIX = "IME1-AAD\u0000".toByteArray(Charsets.UTF_8)
    private val WRAP_PREFIX = "IME1-WRAP\u0000".toByteArray(Charsets.UTF_8)

    fun content(
        routing: Ime1Routing,
        contentType: Ime1ContentType,
        flags: Int,
        formatVersion: Int = Ime1Header.FORMAT_VERSION,
    ): ByteArray =
        CONTENT_PREFIX +
            Ime1Lp.u8(formatVersion) +
            Ime1Lp.u8(Ime1Header.CONTENT_CIPHER_AES_256_GCM) +
            Ime1Lp.u8(Ime1Header.KDF_HKDF_SHA256) +
            Ime1Lp.u8(contentType.wireValue) +
            Ime1Lp.u8(flags) +
            Ime1Lp.lpUtf8(routing.conversationId) +
            Ime1Lp.lpUtf8(routing.clientMessageId) +
            Ime1Lp.lpUtf8(routing.senderUserId) +
            Ime1Lp.lpUtf8(routing.senderDeviceId) +
            Ime1Lp.u64(routing.clientSentAtMillis) +
            Ime1Lp.lpUtf8(routing.replyToMessageId ?: "") +
            Ime1Lp.lpUtf8(routing.threadId ?: "") +
            Ime1Lp.lpUtf8(routing.editTargetMessageId ?: "") +
            Ime1Lp.u32(routing.editVersion) +
            Ime1Lp.lpUtf8(routing.attachmentManifestHash ?: "")

    fun wrap(
        dskId: Int,
        direction: Ime1Direction,
        targetDeviceId: String,
        sessionId: String,
        conversationId: String,
        clientMessageId: String,
        formatVersion: Int = Ime1Header.FORMAT_VERSION,
    ): ByteArray =
        WRAP_PREFIX +
            Ime1Lp.u8(formatVersion) +
            Ime1Lp.u8(Ime1Header.KEY_WRAP_CIPHER_AES_256_GCM) +
            Ime1Lp.u32(dskId) +
            Ime1Lp.u8(direction.wireValue) +
            Ime1Lp.lpUtf8(targetDeviceId) +
            Ime1Lp.lpUtf8(sessionId) +
            Ime1Lp.lpUtf8(conversationId) +
            Ime1Lp.lpUtf8(clientMessageId)
}
