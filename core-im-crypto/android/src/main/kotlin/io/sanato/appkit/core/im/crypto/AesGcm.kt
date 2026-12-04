package io.sanato.appkit.core.im.crypto

import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Thin AES-256-GCM wrapper. Exists so the (many) call sites cannot each pick a
 * different tag length or forget `updateAAD`; it is not a new primitive.
 *
 * JCE appends the 16-byte tag to the ciphertext, so [seal] returns
 * `ciphertext || tag` and [open] takes the same shape — the container helpers
 * split it back out at the offsets the spec fixes.
 */
internal object AesGcm {
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val TAG_BITS = 128
    private const val KEY_BYTES = 32

    fun seal(
        key: ByteArray,
        nonce: ByteArray,
        plaintext: ByteArray,
        aad: ByteArray,
    ): ByteArray {
        requireKey(key)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BITS, nonce))
        cipher.updateAAD(aad)
        return cipher.doFinal(plaintext)
    }

    fun open(
        key: ByteArray,
        nonce: ByteArray,
        ciphertextWithTag: ByteArray,
        aad: ByteArray,
        part: String,
    ): ByteArray {
        requireKey(key)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BITS, nonce))
        cipher.updateAAD(aad)
        return try {
            cipher.doFinal(ciphertextWithTag)
        } catch (e: javax.crypto.AEADBadTagException) {
            throw ImCryptoError.AuthenticationFailed(part, e)
        } catch (e: java.security.GeneralSecurityException) {
            throw ImCryptoError.AuthenticationFailed(part, e)
        }
    }

    private fun requireKey(key: ByteArray) {
        if (key.size != KEY_BYTES) throw ImCryptoError.InvalidKey("dsk", key.size)
    }
}
