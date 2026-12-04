package io.sanato.appkit.core.im.crypto

/**
 * The fixed 94-byte `IME1` header plus the ciphertext/tag that follow it.
 *
 * Layout (all integers big-endian, docs/im-sdk-architecture.md §5.4):
 *
 * ```
 * off  len  field
 *   0    4   magic "IME1"
 *   4    1   formatVersion (v1 = 1)
 *   5    1   contentCipher (1 = AES-256-GCM)
 *   6    1   keyWrapCipher (1 = AES-256-GCM)
 *   7    1   kdf           (1 = HKDF-SHA256)
 *   8    2   headerLength  (v1 = 94; readers jump by this, never by struct size)
 *  10    1   contentType   (Ime1ContentType.wireValue)
 *  11    1   flags         (bit0 compressed, bit1 hasAttachment, bit2 edit, bit3 origin)
 *  12    4   dskId
 *  16    1   nonceLength   (12)
 *  17    1   wrappedKeyLength (60 = 12 nonce + 32 CEK + 16 tag)
 *  18    4   payloadLength (plaintext == ciphertext length for GCM)
 *  22   12   contentNonce
 *  34   60   wrappedKey
 *  94    N   ciphertext
 *  94+N 16   contentTag
 * ```
 *
 * Readers must validate `22 + nonceLength + wrappedKeyLength <= headerLength <= 4096`
 * — the v0.1 lower bound of 62 was the actual out-of-bounds bug this rule fixes.
 */
public class Ime1Header private constructor(
    public val formatVersion: Int,
    public val contentCipher: Int,
    public val keyWrapCipher: Int,
    public val kdf: Int,
    public val headerLength: Int,
    public val contentType: Ime1ContentType,
    public val flags: Int,
    public val dskId: Int,
    public val nonceLength: Int,
    public val wrappedKeyLength: Int,
    public val payloadLength: Int,
    private val rawContentNonce: ByteArray,
    private val rawWrappedKey: ByteArray,
) {
    public val contentNonce: ByteArray get() = rawContentNonce.copyOf()

    public val wrappedKey: ByteArray get() = rawWrappedKey.copyOf()

    /** `flags` bit3: 0 = client device, 1 = server / external-channel relay. */
    public val origin: Boolean get() = flags and FLAG_ORIGIN != 0

    /** `flags` bit2: this payload replaces [editTargetId]. */
    public val isEdit: Boolean get() = flags and FLAG_EDIT != 0

    /** `flags` bit1: a `media-manifest`/`file-manifest` body follows. */
    public val hasAttachment: Boolean get() = flags and FLAG_ATTACHMENT != 0

    /** Total container size this header declares: header + ciphertext + GCM tag. */
    public val totalLength: Int get() = headerLength + payloadLength + CONTENT_TAG_LENGTH

    internal fun copyWithDskId(newDskId: Int): Ime1Header =
        Ime1Header(
            formatVersion = formatVersion,
            contentCipher = contentCipher,
            keyWrapCipher = keyWrapCipher,
            kdf = kdf,
            headerLength = headerLength,
            contentType = contentType,
            flags = flags,
            dskId = newDskId,
            nonceLength = nonceLength,
            wrappedKeyLength = wrappedKeyLength,
            payloadLength = payloadLength,
            rawContentNonce = rawContentNonce,
            rawWrappedKey = rawWrappedKey,
        )

    /**
     * Parses the header only — this is what a gateway/routing layer needs before
     * it knows which `DSK` to fetch. Never decrypts. Every structural violation
     * fails closed with an [ImCryptoError]: the container has no "lenient mode"
     * on purpose (silent downgrades are the attack).
     */
    public companion object {
        public const val MAGIC: Int = 0x494D4531 // "IME1"
        public const val FORMAT_VERSION: Int = 1
        public const val CONTENT_CIPHER_AES_256_GCM: Int = 1
        public const val KEY_WRAP_CIPHER_AES_256_GCM: Int = 1
        public const val KDF_HKDF_SHA256: Int = 1
        public const val CONTENT_NONCE_LENGTH: Int = 12
        public const val WRAPPED_KEY_LENGTH: Int = 60
        public const val CONTENT_TAG_LENGTH: Int = 16
        public const val HEADER_LENGTH: Int = 94
        public const val MIN_PREFIX_LENGTH: Int = 22
        public const val MAX_HEADER_LENGTH: Int = 4096

        public const val FLAG_COMPRESSED: Int = 1 shl 0
        public const val FLAG_ATTACHMENT: Int = 1 shl 1
        public const val FLAG_EDIT: Int = 1 shl 2
        public const val FLAG_ORIGIN: Int = 1 shl 3
        private const val RESERVED_FLAGS_MASK: Int = 0xF0

        public fun parse(bytes: ByteArray): Ime1Header {
            if (bytes.size < MIN_PREFIX_LENGTH) {
                throw ImCryptoError.Truncated("header-prefix", MIN_PREFIX_LENGTH, bytes.size)
            }
            if (readU32(bytes, 0) != MAGIC) {
                throw ImCryptoError.HeaderCorrupted("bad magic")
            }
            val formatVersion = bytes[4].toInt() and 0xFF
            if (formatVersion != FORMAT_VERSION) {
                throw ImCryptoError.UnsupportedAlgorithm("formatVersion", formatVersion)
            }
            val contentCipher = bytes[5].toInt() and 0xFF
            if (contentCipher != CONTENT_CIPHER_AES_256_GCM) {
                throw ImCryptoError.UnsupportedAlgorithm("contentCipher", contentCipher)
            }
            val keyWrapCipher = bytes[6].toInt() and 0xFF
            if (keyWrapCipher != KEY_WRAP_CIPHER_AES_256_GCM) {
                throw ImCryptoError.UnsupportedAlgorithm("keyWrapCipher", keyWrapCipher)
            }
            val kdf = bytes[7].toInt() and 0xFF
            if (kdf != KDF_HKDF_SHA256) {
                throw ImCryptoError.UnsupportedAlgorithm("kdf", kdf)
            }
            val headerLength = readU16(bytes, 8)
            val contentTypeWire = bytes[10].toInt() and 0xFF
            val contentType =
                Ime1ContentType.fromWire(contentTypeWire)
                    ?: throw ImCryptoError.UnsupportedAlgorithm("contentType", contentTypeWire)
            val flags = bytes[11].toInt() and 0xFF
            if (flags and FLAG_COMPRESSED != 0) {
                throw ImCryptoError.UnsupportedFeature("compression")
            }
            if (flags and RESERVED_FLAGS_MASK != 0) {
                throw ImCryptoError.UnsupportedFeature("reserved-flags=$flags")
            }
            val dskId = readU32(bytes, 12)
            val nonceLength = bytes[16].toInt() and 0xFF
            val wrappedKeyLength = bytes[17].toInt() and 0xFF
            if (nonceLength != CONTENT_NONCE_LENGTH) {
                throw ImCryptoError.UnsupportedAlgorithm("nonceLength", nonceLength)
            }
            if (wrappedKeyLength != WRAPPED_KEY_LENGTH) {
                throw ImCryptoError.UnsupportedAlgorithm("wrappedKeyLength", wrappedKeyLength)
            }
            val minHeaderLength = MIN_PREFIX_LENGTH + nonceLength + wrappedKeyLength
            if (headerLength < minHeaderLength || headerLength > MAX_HEADER_LENGTH) {
                throw ImCryptoError.HeaderCorrupted(
                    "headerLength=$headerLength not in [$minHeaderLength, $MAX_HEADER_LENGTH]",
                )
            }
            if (bytes.size < headerLength) {
                throw ImCryptoError.Truncated("header", headerLength, bytes.size)
            }
            val payloadLength = readU32(bytes, 18)
            if (payloadLength < 0) throw ImCryptoError.HeaderCorrupted("negative payloadLength")
            val declaredTotal = headerLength.toLong() + payloadLength.toLong() + CONTENT_TAG_LENGTH
            if (bytes.size.toLong() < declaredTotal) {
                throw ImCryptoError.Truncated(
                    "ciphertext",
                    declaredTotal.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
                    bytes.size,
                )
            }
            if (bytes.size.toLong() > declaredTotal) {
                throw ImCryptoError.HeaderCorrupted(
                    "trailing bytes: expected $declaredTotal, actual ${bytes.size}",
                )
            }
            val contentNonce = bytes.copyOfRange(MIN_PREFIX_LENGTH, MIN_PREFIX_LENGTH + nonceLength)
            val wrappedKey =
                bytes.copyOfRange(
                    MIN_PREFIX_LENGTH + nonceLength,
                    MIN_PREFIX_LENGTH + nonceLength + wrappedKeyLength,
                )
            return Ime1Header(
                formatVersion = formatVersion,
                contentCipher = contentCipher,
                keyWrapCipher = keyWrapCipher,
                kdf = kdf,
                headerLength = headerLength,
                contentType = contentType,
                flags = flags,
                dskId = dskId,
                nonceLength = nonceLength,
                wrappedKeyLength = wrappedKeyLength,
                payloadLength = payloadLength,
                rawContentNonce = contentNonce,
                rawWrappedKey = wrappedKey,
            )
        }

        internal fun encode(
            contentType: Ime1ContentType,
            flags: Int,
            dskId: Int,
            contentNonce: ByteArray,
            wrappedKey: ByteArray,
            payloadLength: Int,
            headerLength: Int = HEADER_LENGTH,
        ): ByteArray {
            val out = ByteArray(headerLength)
            writeU32(out, 0, MAGIC)
            out[4] = FORMAT_VERSION.toByte()
            out[5] = CONTENT_CIPHER_AES_256_GCM.toByte()
            out[6] = KEY_WRAP_CIPHER_AES_256_GCM.toByte()
            out[7] = KDF_HKDF_SHA256.toByte()
            writeU16(out, 8, headerLength)
            out[10] = contentType.wireValue.toByte()
            out[11] = flags.toByte()
            writeU32(out, 12, dskId)
            out[16] = CONTENT_NONCE_LENGTH.toByte()
            out[17] = WRAPPED_KEY_LENGTH.toByte()
            writeU32(out, 18, payloadLength)
            contentNonce.copyInto(out, MIN_PREFIX_LENGTH)
            wrappedKey.copyInto(out, MIN_PREFIX_LENGTH + CONTENT_NONCE_LENGTH)
            return out
        }

        private fun readU16(
            bytes: ByteArray,
            offset: Int,
        ): Int = ((bytes[offset].toInt() and 0xFF) shl 8) or (bytes[offset + 1].toInt() and 0xFF)

        private fun readU32(
            bytes: ByteArray,
            offset: Int,
        ): Int =
            ((bytes[offset].toInt() and 0xFF) shl 24) or
                ((bytes[offset + 1].toInt() and 0xFF) shl 16) or
                ((bytes[offset + 2].toInt() and 0xFF) shl 8) or
                (bytes[offset + 3].toInt() and 0xFF)

        private fun writeU16(
            bytes: ByteArray,
            offset: Int,
            value: Int,
        ) {
            bytes[offset] = (value ushr 8 and 0xFF).toByte()
            bytes[offset + 1] = (value and 0xFF).toByte()
        }

        private fun writeU32(
            bytes: ByteArray,
            offset: Int,
            value: Int,
        ) {
            bytes[offset] = (value ushr 24 and 0xFF).toByte()
            bytes[offset + 1] = (value ushr 16 and 0xFF).toByte()
            bytes[offset + 2] = (value ushr 8 and 0xFF).toByte()
            bytes[offset + 3] = (value and 0xFF).toByte()
        }
    }
}
