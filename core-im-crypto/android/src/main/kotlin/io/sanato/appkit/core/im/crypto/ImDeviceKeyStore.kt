package io.sanato.appkit.core.im.crypto

/**
 * The device identity seam (`DIK`).
 *
 * Deliberate shape (docs/im-sdk-architecture.md §4.7, `im-auth-without-app-auth.md` §8):
 * - only `ByteArray` crosses this boundary — no `PrivateKey`, `SecretKey`,
 *   `Cipher`, `KeyStore` or vendor type appears in a published signature
 *   (ADR 0009 / ADR 0011).
 * - the private key is non-exportable; [sign] and [keyAgreement] are the only
 *   ways to use it. On Android the production implementation wraps
 *   `AndroidKeyStore`; on iOS, `SecureEnclave.P256.KeyAgreement`.
 * - [keyAgreement] / [unwrapRsa] return `null` when the platform cannot do it.
 *   That is the API 24–30 fallback (`RSA_OAEP_SHA256`), not an error the caller
 *   should retry — the handshake negotiates the mode up front.
 *
 * This interface is Tier 0: it must stay independent of `:core-im`, transport
 * and anything Hilt. `:im-hilt` binds the real implementation.
 */
public interface ImDeviceKeyStore {
    /** X.509 `SubjectPublicKeyInfo` DER of the P-256 identity key. */
    public fun publicKey(): ByteArray

    /**
     * X.509 SPKI DER of the RSA-2048 wrapping key used by the `RSA_OAEP_SHA256`
     * fallback (API 24–30, where Keystore cannot agree EC keys). Sent once at
     * enrollment; `null` when the platform never needs the fallback.
     */
    public fun rsaWrapPublicKey(): ByteArray? = null

    /** DER-encoded ECDSA P-256 / SHA-256 signature over [data]. */
    public fun sign(data: ByteArray): ByteArray

    /**
     * ECDH with a peer P-256 public key (X.509 SPKI DER).
     *
     * @return the raw shared secret `Z`, or `null` if this platform/key cannot
     *   agree keys (API < 31 Keystore); the caller then uses the RSA fallback.
     */
    public fun keyAgreement(peerPublicKey: ByteArray): ByteArray? = null

    /**
     * RSA-OAEP-SHA256 unwrap of the server's `wrappedMasterSecret`
     * (API 24–30 fallback). `null` when unavailable.
     */
    public fun unwrapRsa(wrappedMasterSecret: ByteArray): ByteArray? = null
}
