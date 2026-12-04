package io.sanato.appkit.core.im.crypto

import java.security.SecureRandom

/**
 * The `IME1` container codec (normative, docs/im-sdk-architecture.md §5.4–§5.5).
 *
 * One instance is cheap and stateless apart from the injected randomness seam —
 * hold one per process. `seal`/`open` never touch the network and never touch
 * storage; they are pure byte transforms on top of AES-256-GCM.
 *
 * Key policy recap (do not relax any of it without a §5 review):
 * - `CEK` and the content nonce are **per message**, freshly random.
 * - The CEK is wrapped with a **direction-specific** `DSK` ([Ime1Direction]) so
 *   c2s and s2c never share a key. `AAD_wrap` binds `dskId`, direction, target
 *   device, session and message id, which is what kills reflection attacks.
 * - `AAD` binds the algorithm header plus every routing field the outer JSON
 *   carries, so a spliced/cross-conversation ciphertext fails closed.
 */
public class Ime1Codec(
    private val randomBytes: (Int) -> ByteArray = { size -> ImSecureRandom.bytes(size) },
    private val maxEnvelopeBytes: Int = DEFAULT_MAX_ENVELOPE_BYTES,
) {
    /**
     * Parses only the fixed header. A gateway needs this before it knows which
     * `DSK` to resolve; it also lets `:core-im` route/dedupe without decrypting.
     */
    public fun parseHeader(sealed: ByteArray): Ime1Header = Ime1Header.parse(sealed)

    /**
     * @param dsk the direction's session key (`DSK_c2s` when [direction] is C2S).
     * @param sessionId the handshake session that produced [dsk]; authenticated.
     * @param dskId the key id that [dsk] belongs to; written into the header and
     *   authenticated by `AAD_wrap`.
     * @param targetDeviceId the device that must be able to unwrap: the sender's
     *   own `deviceId` for a c2s envelope, the recipient's for s2c.
     */
    public fun seal(
        plaintext: ByteArray,
        routing: Ime1Routing,
        dsk: ByteArray,
        direction: Ime1Direction,
        sessionId: String,
        dskId: Int,
        targetDeviceId: String,
    ): ByteArray {
        if (plaintext.size > maxEnvelopeBytes) {
            throw ImCryptoError.ContentTooLarge(plaintext.size, maxEnvelopeBytes)
        }
        val cek = randomBytes(CEK_LENGTH)
        try {
            val contentNonce = randomBytes(Ime1Header.CONTENT_NONCE_LENGTH)
            val contentAad = Ime1Aad.content(routing, routing.contentType, routing.flagsBits)
            val ciphertext = AesGcm.seal(cek, contentNonce, plaintext, contentAad)

            val wrapNonce = randomBytes(Ime1Header.CONTENT_NONCE_LENGTH)
            val wrapAad =
                Ime1Aad.wrap(
                    dskId = dskId,
                    direction = direction,
                    targetDeviceId = targetDeviceId,
                    sessionId = sessionId,
                    conversationId = routing.conversationId,
                    clientMessageId = routing.clientMessageId,
                )
            val wrappedCek = AesGcm.seal(dsk, wrapNonce, cek, wrapAad)
            val wrappedKey = wrapNonce + wrappedCek
            check(wrappedKey.size == Ime1Header.WRAPPED_KEY_LENGTH) {
                "wrappedKey must be ${Ime1Header.WRAPPED_KEY_LENGTH} bytes"
            }

            val header =
                Ime1Header.encode(
                    contentType = routing.contentType,
                    flags = routing.flagsBits,
                    dskId = dskId,
                    contentNonce = contentNonce,
                    wrappedKey = wrappedKey,
                    payloadLength = plaintext.size,
                )
            return header + ciphertext
        } finally {
            cek.fill(0)
        }
    }

    /**
     * Rebuilds `AAD` from the caller-supplied routing fields and verifies
     * `AAD_wrap`, then the content tag. `dskId` and the algorithm ids come from
     * the sealed header, never from the caller — the header is what the sender
     * authenticated.
     *
     * @throws ImCryptoError on any structural or authentication failure.
     */
    public fun open(
        sealed: ByteArray,
        routing: Ime1Routing,
        dsk: ByteArray,
        direction: Ime1Direction,
        sessionId: String,
        targetDeviceId: String,
    ): ByteArray {
        val hardMaxSealed = maxEnvelopeBytes.toLong() + Ime1Header.MAX_HEADER_LENGTH + Ime1Header.CONTENT_TAG_LENGTH
        if (sealed.size.toLong() > hardMaxSealed) {
            throw ImCryptoError.ContentTooLarge(sealed.size, maxEnvelopeBytes)
        }
        val header = parseHeader(sealed)
        if (header.payloadLength > maxEnvelopeBytes) {
            throw ImCryptoError.ContentTooLarge(header.payloadLength, maxEnvelopeBytes)
        }
        // The outer JSON and the sealed header must agree on the authenticated
        // content type/flags; a disagreement means someone rewrote routing.
        if (header.contentType != routing.contentType) {
            throw ImCryptoError.AadMismatch(
                field = "contentType",
                outer = routing.contentType.name,
                sealed = header.contentType.name,
            )
        }
        if (header.flags != routing.flagsBits) {
            throw ImCryptoError.AadMismatch(
                field = "flags",
                outer = routing.flagsBits.toString(),
                sealed = header.flags.toString(),
            )
        }

        val wrapAad =
            Ime1Aad.wrap(
                dskId = header.dskId,
                direction = direction,
                targetDeviceId = targetDeviceId,
                sessionId = sessionId,
                conversationId = routing.conversationId,
                clientMessageId = routing.clientMessageId,
            )
        val wrapNonce = header.wrappedKey.copyOfRange(0, Ime1Header.CONTENT_NONCE_LENGTH)
        val wrappedCek = header.wrappedKey.copyOfRange(Ime1Header.CONTENT_NONCE_LENGTH, header.wrappedKey.size)
        val cek = AesGcm.open(dsk, wrapNonce, wrappedCek, wrapAad, part = "wrappedKey")
        try {
            val contentAad = Ime1Aad.content(routing, header.contentType, header.flags)
            val ciphertextStart = header.headerLength
            val ciphertextEnd = ciphertextStart + header.payloadLength + Ime1Header.CONTENT_TAG_LENGTH
            val ciphertextWithTag = sealed.copyOfRange(ciphertextStart, ciphertextEnd)
            return AesGcm.open(cek, header.contentNonce, ciphertextWithTag, contentAad, part = "content")
        } finally {
            cek.fill(0)
        }
    }

    public companion object {
        /** 32-byte content encryption key. */
        public const val CEK_LENGTH: Int = 32

        /**
         * Upper bound for a single plaintext. Slack's own cap is much smaller
         * (~2.4 KB after base64/JSON overhead); this is the hard safety net so a
         * malformed `payloadLength` can never make a reader allocate unbounded.
         */
        public const val DEFAULT_MAX_ENVELOPE_BYTES: Int = 1 shl 20
    }
}

/** Kept out of the public API — consumers must not be able to swap in a predictable RNG. */
internal object ImSecureRandom {
    private val random = SecureRandom()

    fun bytes(size: Int): ByteArray = ByteArray(size).also { random.nextBytes(it) }
}
