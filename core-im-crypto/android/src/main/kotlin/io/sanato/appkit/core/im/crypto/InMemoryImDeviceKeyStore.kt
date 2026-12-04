package io.sanato.appkit.core.im.crypto

import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.MGF1ParameterSpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource

/**
 * A software `ImDeviceKeyStore` for tests, previews and the demo app.
 *
 * **Not for production**: the private keys are ordinary JCA `KeyPair`s in the
 * process heap, exportable by a debugger. The production Android implementation
 * is an `AndroidKeyStore`-backed store (StrongBox when available) and lives in
 * the host app or a future `:im-store-*` module — `:core-im-crypto` only defines
 * the seam (docs/im-sdk-architecture.md §10.1).
 *
 * It exists so the protocol layer is testable on a plain JVM: same SHA-256
 * ECDSA, same ECDH, same RSA-OAEP-SHA256 (MGF1-SHA256) shape as the real one.
 */
public class InMemoryImDeviceKeyStore private constructor(
    private val identity: KeyPair,
    private val wrapping: KeyPair,
) : ImDeviceKeyStore {
    override fun publicKey(): ByteArray = identity.public.encoded

    override fun rsaWrapPublicKey(): ByteArray = wrapping.public.encoded

    override fun sign(data: ByteArray): ByteArray =
        Signature.getInstance("SHA256withECDSA").run {
            initSign(identity.private)
            update(data)
            sign()
        }

    override fun keyAgreement(peerPublicKey: ByteArray): ByteArray? =
        try {
            val peer =
                java.security.KeyFactory
                    .getInstance("EC")
                    .generatePublic(java.security.spec.X509EncodedKeySpec(peerPublicKey))
            KeyAgreement.getInstance("ECDH").run {
                init(identity.private)
                doPhase(peer, true)
                generateSecret()
            }
        } catch (ignored: java.security.GeneralSecurityException) {
            null
        }

    override fun unwrapRsa(wrappedMasterSecret: ByteArray): ByteArray? =
        try {
            Cipher
                .getInstance("RSA/ECB/OAEPWithSHA-256AndMGF1Padding")
                .run {
                    init(
                        Cipher.DECRYPT_MODE,
                        wrapping.private,
                        OAEPParameterSpec(
                            "SHA-256",
                            "MGF1",
                            MGF1ParameterSpec.SHA256,
                            PSource.PSpecified.DEFAULT,
                        ),
                    )
                    doFinal(wrappedMasterSecret)
                }
        } catch (ignored: java.security.GeneralSecurityException) {
            null
        }

    public companion object {
        /** A fresh P-256 identity key + RSA-2048 wrapping key, exactly like enrollment. */
        public fun generate(): InMemoryImDeviceKeyStore =
            InMemoryImDeviceKeyStore(
                identity =
                    KeyPairGenerator
                        .getInstance("EC")
                        .apply { initialize(ECGenParameterSpec("secp256r1"), SecureRandom()) }
                        .generateKeyPair(),
                wrapping =
                    KeyPairGenerator
                        .getInstance("RSA")
                        .apply { initialize(2048, SecureRandom()) }
                        .generateKeyPair(),
            )

        /**
         * RFC 5869 / OAEP cross-implementation helper — wraps [masterSecret] for
         * a peer's registered RSA key. Test-only usage; kept here so a server
         * implementation has a reference for the exact OAEP parameters.
         */
        public fun wrapRsa(
            peerRsaPublicKeySpki: ByteArray,
            masterSecret: ByteArray,
        ): ByteArray {
            val peer =
                java.security.KeyFactory
                    .getInstance("RSA")
                    .generatePublic(java.security.spec.X509EncodedKeySpec(peerRsaPublicKeySpki))
            return Cipher
                .getInstance("RSA/ECB/OAEPWithSHA-256AndMGF1Padding")
                .run {
                    init(
                        Cipher.ENCRYPT_MODE,
                        peer,
                        OAEPParameterSpec(
                            "SHA-256",
                            "MGF1",
                            MGF1ParameterSpec.SHA256,
                            PSource.PSpecified.DEFAULT,
                        ),
                    )
                    doFinal(masterSecret)
                }
        }
    }
}
