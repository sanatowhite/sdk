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
    private val keyPair: java.security.KeyPair,
) {
    private var destroyed: Boolean = false

    /** Uncompressed/SPKI DER of the ephemeral public key. */
    public fun publicKey(): ByteArray = keyPair.public.encoded

    /**
     * @return the raw shared secret `Z`, or `null` when the peer key is
     *   malformed or this platform cannot agree EC keys (API < 31).
     */
    public fun agree(peerPublicKeySpki: ByteArray): ByteArray? {
        check(!destroyed) { "ephemeral key was already destroyed" }
        return try {
            val peer =
                java.security.KeyFactory
                    .getInstance("EC")
                    .generatePublic(java.security.spec.X509EncodedKeySpec(peerPublicKeySpki))
            javax.crypto.KeyAgreement.getInstance("ECDH").run {
                init(keyPair.private)
                doPhase(peer, true)
                generateSecret()
            }
        } catch (ignored: java.security.GeneralSecurityException) {
            null
        }
    }

    /** Best-effort zeroisation: JCA gives no handle on the private scalar, so drop the reference. */
    public fun destroy() {
        destroyed = true
    }

    public companion object {
        public fun generate(): Ime1EphemeralKey =
            Ime1EphemeralKey(
                KeyPairGenerator
                    .getInstance("EC")
                    .apply { initialize(ECGenParameterSpec("secp256r1"), java.security.SecureRandom()) }
                    .generateKeyPair(),
            )
    }
}
