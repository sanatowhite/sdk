package io.sanato.appkit.core.im.crypto

import java.security.KeyFactory
import java.security.PublicKey
import java.security.Signature
import java.security.spec.X509EncodedKeySpec

/**
 * P-256 ECDSA verification against a public key the verifying side already
 * trusts (the pinned `SIK` public key, or the `DIK` registered for a device).
 *
 * Signing is *not* here: it must happen inside a `ImDeviceKeyStore` whose
 * private key never leaves Keystore/Secure Enclave. This helper only ever sees
 * public keys, which is why it can live in a zero-dependency module.
 */
public object Ime1Signature {
    private const val ALGORITHM = "SHA256withECDSA"
    private const val KEY_ALGORITHM = "EC"

    /**
     * @param publicKeySpki X.509 `SubjectPublicKeyInfo` DER (what
     *   `ImDeviceKeyStore.publicKey()` returns).
     * @param signatureDer DER-encoded ECDSA signature (JCE's default output).
     * @return `false` for a bad signature *or* an unparsable key — never throws
     *   on attacker-controlled input.
     */
    public fun verify(
        publicKeySpki: ByteArray,
        data: ByteArray,
        signatureDer: ByteArray,
    ): Boolean =
        try {
            val key = decode(publicKeySpki)
            Signature.getInstance(ALGORITHM).run {
                initVerify(key)
                update(data)
                verify(signatureDer)
            }
        } catch (ignored: java.security.GeneralSecurityException) {
            false
        } catch (ignored: IllegalArgumentException) {
            false
        }

    private fun decode(publicKeySpki: ByteArray): PublicKey =
        KeyFactory.getInstance(KEY_ALGORITHM).generatePublic(X509EncodedKeySpec(publicKeySpki))
}
