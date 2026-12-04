package io.sanato.appkit.core.im.crypto

/**
 * The one and only length-prefix encoding used by `IME1` (normative).
 *
 * `AAD`, `AAD_wrap` and the session transcripts are **not** JSON: key order,
 * whitespace, number formatting and Unicode normalisation are all ways two
 * implementations can compute different bytes for the same logical value
 * (docs/im-sdk-architecture.md §5.5). These helpers are the shared contract —
 * every implementation (Android, iOS, server) must reuse this exact
 * big-endian layout, and the committed fixtures assert it byte for byte.
 *
 * ```
 * lp(x: String)  = u32_be(utf8ByteLength(x)) || utf8(x)
 * lp(x: ByteArray) = u32_be(size)            || x
 * ```
 */
public object Ime1Lp {
    /** Big-endian unsigned 8-bit, widened to Int. Values are not range-checked to stay cheap. */
    public fun u8(value: Int): ByteArray = byteArrayOf((value and 0xFF).toByte())

    /** Big-endian unsigned 32-bit. */
    public fun u32(value: Int): ByteArray =
        byteArrayOf(
            (value ushr 24 and 0xFF).toByte(),
            (value ushr 16 and 0xFF).toByte(),
            (value ushr 8 and 0xFF).toByte(),
            (value and 0xFF).toByte(),
        )

    /** Big-endian unsigned 64-bit. */
    public fun u64(value: Long): ByteArray =
        byteArrayOf(
            (value ushr 56 and 0xFF).toByte(),
            (value ushr 48 and 0xFF).toByte(),
            (value ushr 40 and 0xFF).toByte(),
            (value ushr 32 and 0xFF).toByte(),
            (value ushr 24 and 0xFF).toByte(),
            (value ushr 16 and 0xFF).toByte(),
            (value ushr 8 and 0xFF).toByte(),
            (value and 0xFF).toByte(),
        )

    /** `u32_be(byteLength) || utf8`. */
    public fun lpUtf8(value: String): ByteArray {
        val bytes = value.toByteArray(Charsets.UTF_8)
        return u32(bytes.size) + bytes
    }

    /** `u32_be(size) || bytes` — binary fields are never UTF-8 encoded. */
    public fun lpBytes(value: ByteArray): ByteArray = u32(value.size) + value

    /** Every `lp()` of a UTF-8 ASCII label, used by the transcript builders. */
    public fun lp(value: String): ByteArray = lpUtf8(value)

    /**
     * Packs a byte array as `u8(len) || bytes` — only for the fixed-size
     * algorithm-id blocks at the front of the container.
     */
    public fun prefixed(value: ByteArray): ByteArray = u8(value.size) + value
}
