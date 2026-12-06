package io.sanato.appkit.core.im.crypto

import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec

/**
 * Per-handshake ephemeral P-256 key pair (`EphC` on the device side).
 *
 * Kept in `:core-im-crypto` so the session layer never has to know how ECDH is
 * performed, and so the private half can be dropped as soon as `Z` is derived —
 * an ephemeral key that outlives the handshake defeats the point of being
 * ephemeral (docs/im-sdk-architecture.md §5.3).
 *
 * Hold it for exactly one `session.request`: create, send the public half, then
 * [destroy]. Not reusable, not serialisable.
 */
public class Ime1EphemeralKey private constructor(
    private var keyPair: java.security.KeyPair?,
) {
    private var destroyed: Boolean = false

    /**
     * SPKI DER of the ephemeral public key.
     *
     * Kept for in-process callers (tests, key-schedule checks). It is **not** the wire format:
     * the protocol carries a 65-byte uncompressed X9.63 point, so anything that leaves the process
     * must use [publicKeyX963].
     */
    public fun publicKey(): ByteArray {
        val kp = keyPair
        check(!destroyed && kp != null) { "ephemeral key was already destroyed" }
        return kp.public.encoded
    }

    /** 65-byte uncompressed X9.63 point (`0x04 || X || Y`), the `clientEphPub` wire form. */
    public fun publicKeyX963(): ByteArray {
        val kp = keyPair
        check(!destroyed && kp != null) { "ephemeral key was already destroyed" }
        val ec = kp.public as java.security.interfaces.ECPublicKey
        val out = ByteArray(65)
        out[0] = 0x04
        writeFixed(ec.w.affineX, out, 1)
        writeFixed(ec.w.affineY, out, 33)
        return out
    }

    /**
     * @return the raw shared secret `Z`, or `null` when the peer key is
     *   malformed or this platform cannot agree EC keys.
     */
    public fun agree(peerPublicKeySpki: ByteArray): ByteArray? {
        val kp = keyPair
        check(!destroyed && kp != null) { "ephemeral key was already destroyed" }
        return try {
            val params = (kp.private as java.security.interfaces.ECPrivateKey).params
            val peer = peerPublicKey(peerPublicKeySpki, params) ?: return null
            javax.crypto.KeyAgreement.getInstance("ECDH").run {
                init(kp.private)
                doPhase(peer, true)
                generateSecret()
            }
        } catch (ignored: java.security.GeneralSecurityException) {
            null
        }
    }

    /**
     * Accepts both wire forms on purpose: the hub sends the 65-byte X9.63 point, while persisted
     * material and test vectors are SPKI DER. Guessing wrong here shows up as a bogus shared
     * secret, not an exception, so both are tried explicitly.
     */
    private fun peerPublicKey(
        raw: ByteArray,
        params: java.security.spec.ECParameterSpec,
    ): java.security.PublicKey? {
        val factory = ecKeyFactory()
        runCatching { factory.generatePublic(java.security.spec.X509EncodedKeySpec(raw)) }
            .getOrNull()
            ?.let { return it }
        if (raw.size != 65 || raw[0] != 0x04.toByte()) return null
        // Curve parameters come from our own private key rather than AlgorithmParameters: the
        // latter needs a provider round-trip that Android does not guarantee on every device,
        // and a failure there is indistinguishable from a bad peer key.
        val point =
            java.security.spec.ECPoint(
                java.math.BigInteger(1, raw.copyOfRange(1, 33)),
                java.math.BigInteger(1, raw.copyOfRange(33, 65)),
            )
        return factory.generatePublic(java.security.spec.ECPublicKeySpec(point, params))
    }

    /** Big-endian fixed-width encoding: a short coordinate must still occupy 32 bytes. */
    private fun writeFixed(
        value: java.math.BigInteger,
        out: ByteArray,
        offset: Int,
    ) {
        val bytes = value.toByteArray()
        val skip = if (bytes.size > 32) bytes.size - 32 else 0
        val width = bytes.size - skip
        System.arraycopy(bytes, skip, out, offset + (32 - width), width)
    }

    /** Best-effort zeroisation: JCA gives no handle on the private scalar, so drop the reference. */
    public fun destroy() {
        destroyed = true
        keyPair = null
    }


    /**
     * A software `KeyFactory` for EC.
     *
     * `KeyFactory.getInstance("EC")` can resolve to the **AndroidKeyStore** provider, whose SPI
     * refuses `X509EncodedKeySpec` / `ECPublicKeySpec` with "To generate a key pair in Android
     * Keystore, use KeyPairGenerator initialized with KeyGenParameterSpec". A peer's public key is
     * not hardware-backed, so the software providers are tried by name first.
     */
    private fun ecKeyFactory(): java.security.KeyFactory =
        SOFTWARE_EC_PROVIDERS
            .firstNotNullOfOrNull { name -> runCatching { java.security.KeyFactory.getInstance("EC", name) }.getOrNull() }
            ?: java.security.KeyFactory.getInstance("EC")

    public companion object {
        /** Provider names that expose a software EC `KeyFactory`, most specific first. */
        private val SOFTWARE_EC_PROVIDERS = listOf("AndroidOpenSSL", "BC", "Conscrypt", "SunEC")

        public fun generate(): Ime1EphemeralKey =
            Ime1EphemeralKey(
                KeyPairGenerator
                    .getInstance("EC")
                    .apply { initialize(ECGenParameterSpec("secp256r1"), java.security.SecureRandom()) }
                    .generateKeyPair(),
            )
    }
}
