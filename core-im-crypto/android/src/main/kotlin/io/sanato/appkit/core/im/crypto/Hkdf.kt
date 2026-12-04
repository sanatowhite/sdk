package io.sanato.appkit.core.im.crypto

import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * HKDF-SHA256 (RFC 5869), hand-rolled on top of `javax.crypto.Mac` the same way
 * `:logkit` hand-rolls its HKDF — the module has a hard "zero third-party
 * runtime dependencies" rule, and this is ~30 lines of a fully specified
 * standard, not a novel construction.
 *
 * Covered by `hkdf-dsk.json` against RFC 5869 test vectors; do not "simplify"
 * the extract-then-expand order or the counter handling.
 */
public object Hkdf {
    private const val HMAC_SHA256 = "HmacSHA256"
    private const val HASH_LEN = 32

    /**
     * @param ikm input keying material (the ECDH `Z` or the RSA-unwrapped master secret).
     * @param salt per-handshake transcript digest — never empty in `IME1`.
     * @param info context label + length-prefixed binding fields; see §5.3.
     * @param length requested output length in bytes; must be `1..255 * 32`.
     */
    public fun deriveSha256(
        ikm: ByteArray,
        salt: ByteArray,
        info: ByteArray,
        length: Int,
    ): ByteArray {
        require(length in 1..(255 * HASH_LEN)) { "HKDF length out of range: $length" }
        val prk = extract(salt, ikm)
        return expand(prk, info, length)
    }

    private fun extract(
        salt: ByteArray,
        ikm: ByteArray,
    ): ByteArray {
        val mac = Mac.getInstance(HMAC_SHA256)
        // RFC 5869: if salt is absent, use HashLen zero bytes.
        mac.init(SecretKeySpec(if (salt.isEmpty()) ByteArray(HASH_LEN) else salt, HMAC_SHA256))
        return mac.doFinal(ikm)
    }

    private fun expand(
        prk: ByteArray,
        info: ByteArray,
        length: Int,
    ): ByteArray {
        val mac = Mac.getInstance(HMAC_SHA256)
        mac.init(SecretKeySpec(prk, HMAC_SHA256))
        val output = ByteArray(length)
        var previous = ByteArray(0)
        var offset = 0
        var counter = 1
        while (offset < length) {
            mac.reset()
            mac.update(previous)
            mac.update(info)
            mac.update(counter.toByte())
            previous = mac.doFinal()
            val take = minOf(previous.size, length - offset)
            previous.copyInto(output, offset, 0, take)
            offset += take
            counter++
        }
        return output
    }
}
