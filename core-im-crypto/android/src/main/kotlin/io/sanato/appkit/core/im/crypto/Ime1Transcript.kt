package io.sanato.appkit.core.im.crypto

import java.security.MessageDigest

/**
 * Transcript builders for the three signatures in the protocol, plus the
 * two-direction `DSK` derivation. Every byte here is normative: a server
 * implementation in another language must reproduce these exact prefixes and
 * length-prefixed fields (docs/im-sdk-architecture.md §5.3, §5.3.1).
 *
 * Binary fields (`clientEphPub`, `serverEphPub`, `wrappedMasterSecret`,
 * `clientNonce`, `serverNonce`, `dikPublicKey`) are length-prefixed **raw
 * bytes**; every other field is length-prefixed UTF-8. Mixing the two is the
 * classic source of "it works in Kotlin and fails in Swift".
 */
public object Ime1Transcript {
    private val REQUEST_PREFIX = "IM-SESSION-V1\u0000".toByteArray(Charsets.UTF_8)
    private val RESPONSE_PREFIX = "IM-SESSION-V1-SERVER\u0000".toByteArray(Charsets.UTF_8)
    private val ENROLL_PREFIX = "IM-ENROLL-V1\u0000".toByteArray(Charsets.UTF_8)
    private val REGISTERED_PREFIX = "IM-DEVICE-REGISTERED-V1\u0000".toByteArray(Charsets.UTF_8)

    /**
     * Signed by the device's `DIK` (ECDSA P-256 / SHA-256).
     *
     * @param clientEphPub raw uncompressed P-256 point, or an empty array in the
     *   RSA fallback mode.
     */
    public fun sessionRequest(
        deviceId: String,
        keyAgreement: String,
        clientEphPub: ByteArray,
        clientNonce: ByteArray,
        serverKeyId: String,
        clientTimestamp: Long,
    ): ByteArray =
        REQUEST_PREFIX +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(keyAgreement) +
            Ime1Lp.lpBytes(clientEphPub) +
            Ime1Lp.lpBytes(clientNonce) +
            Ime1Lp.lpUtf8(serverKeyId) +
            Ime1Lp.u64(clientTimestamp)

    /**
     * Signed by the server's `SIK`. Covers the negotiated algorithms, `dskId`,
     * expiry and all key material — that coverage is what stops a MITM from
     * downgrading the algorithm or injecting a wrapped all-zero master secret
     * (docs/im-sdk-architecture.md §0.2 S2).
     *
     * The same bytes are the HKDF `salt` input (`salt = SHA-256(transcript)`).
     */
    public fun sessionResponse(
        sessionId: String,
        dskId: Int,
        deviceId: String,
        serverKeyId: String,
        keyAgreement: String,
        clientEphPub: ByteArray,
        serverEphPub: ByteArray,
        wrappedMasterSecret: ByteArray,
        clientNonce: ByteArray,
        serverNonce: ByteArray,
        serverTimestamp: Long,
        expiresAt: Long,
    ): ByteArray =
        RESPONSE_PREFIX +
            Ime1Lp.lpUtf8(sessionId) +
            Ime1Lp.u32(dskId) +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(serverKeyId) +
            Ime1Lp.lpUtf8(keyAgreement) +
            Ime1Lp.lpBytes(clientEphPub) +
            Ime1Lp.lpBytes(serverEphPub) +
            Ime1Lp.lpBytes(wrappedMasterSecret) +
            Ime1Lp.lpBytes(clientNonce) +
            Ime1Lp.lpBytes(serverNonce) +
            Ime1Lp.u64(serverTimestamp) +
            Ime1Lp.u64(expiresAt)

    /**
     * Signed by the server's `SIK` as the `device.registered` acknowledgement.
     * Covers the server-assigned `uid` so a malicious relay cannot bind the
     * device to a uid of its choosing.
     */
    public fun deviceRegistered(
        deviceId: String,
        uid: String,
        nonce: ByteArray,
        timestamp: Long,
    ): ByteArray =
        REGISTERED_PREFIX +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(uid) +
            Ime1Lp.lpBytes(nonce) +
            Ime1Lp.u64(timestamp)

    /** Signed by the device's `DIK` during first-time enrollment (auth doc §7.1). */
    public fun enroll(
        deviceId: String,
        dikPublicKey: ByteArray,
        enrollmentCode: String,
        nonce: ByteArray,
        timestamp: Long,
    ): ByteArray =
        ENROLL_PREFIX +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpBytes(dikPublicKey) +
            Ime1Lp.lpUtf8(enrollmentCode) +
            Ime1Lp.lpBytes(nonce) +
            Ime1Lp.u64(timestamp)
}

/**
 * `DSK_c2s` / `DSK_s2c` derivation (docs/im-sdk-architecture.md §5.3).
 *
 * Two independent keys, one per direction, each with its own in-memory nonce
 * counter — sharing one key between directions is what produced the v0.1
 * nonce-collision / reflection findings (S1). Do not collapse this into one
 * key "for simplicity".
 */
public object Ime1KeySchedule {
    private const val INFO_C2S = "im/dsk/c2s/v1"
    private const val INFO_S2C = "im/dsk/s2c/v1"

    /**
     * @param masterSecret ECDH `Z` (or the RSA-OAEP-unwrapped 32-byte secret).
     * @param transcript the exact bytes covered by the server signature
     *   ([Ime1Transcript.sessionResponse]).
     */
    public fun derive(
        masterSecret: ByteArray,
        transcript: ByteArray,
        deviceId: String,
        sessionId: String,
        dskId: Int,
    ): Ime1SessionKeys {
        val salt = MessageDigest.getInstance("SHA-256").digest(transcript)
        return Ime1SessionKeys(
            c2s =
                Hkdf.deriveSha256(
                    ikm = masterSecret,
                    salt = salt,
                    info = info(INFO_C2S, deviceId, sessionId, dskId),
                    length = 32,
                ),
            s2c =
                Hkdf.deriveSha256(
                    ikm = masterSecret,
                    salt = salt,
                    info = info(INFO_S2C, deviceId, sessionId, dskId),
                    length = 32,
                ),
        )
    }

    private fun info(
        label: String,
        deviceId: String,
        sessionId: String,
        dskId: Int,
    ): ByteArray =
        label.toByteArray(Charsets.UTF_8) +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(sessionId) +
            Ime1Lp.u32(dskId)
}
