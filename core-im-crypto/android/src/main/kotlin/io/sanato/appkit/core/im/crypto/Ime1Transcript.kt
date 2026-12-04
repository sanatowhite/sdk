package io.sanato.appkit.core.im.crypto

import java.security.MessageDigest

/**
 * Transcript builders for the signed messages in the protocol, plus the
 * two-direction `DSK` derivation. Every byte here is normative: the server
 * (`power/internal/imhub/canonical.go`) and the iOS mirror must reproduce these
 * exact prefixes and length-prefixed fields (docs/im-sdk-architecture.md §5.3,
 * §5.3.1), and `core-im-crypto/fixtures/transcript-*.json` is the proof.
 *
 * ## Protocol V2 (host-bound)
 *
 * V2 exists because a signature captured against one Power host must not be
 * replayable against another. The hub's identity (`hostId = upper-hex of
 * SHA-256(SIK SPKI DER)[:8]`) is the first length-prefixed field of every V2
 * transcript; nonce state is per-host, so without it the host boundary was the
 * only thing separating two servers.
 *
 * | transcript | prefix | payload |
 * |---|---|---|
 * | session.request (device signs) | `IM-SESSION-V2\0` | hostId, deviceId, keyAgreement, clientEphPub, clientNonce, serverKeyId, u64(ts) |
 * | session.response (server signs) | `IM-SESSION-V2-SERVER\0` | hostId, sessionId, u32(dskId), deviceId, serverKeyId, keyAgreement, clientEphPub, serverEphPub, wrappedMasterSecret, clientNonce, serverNonce, u64(serverTimestamp), u64(expiresAt) |
 * | request (device signs) | `IM-REQ-V2\0` | hostId, deviceId, method, path, sha256(body), u64(ts), u64(seq), nonce |
 * | response (server signs) | `IM-RESP-V2\0` | hostId, deviceId, nonce, method, path, u32(status), sha256(body) |
 *
 * `clientEphPub` / `clientNonce` / `serverEphPub` / `wrappedMasterSecret` /
 * `serverNonce` are the **Base64 strings exactly as carried on the wire**, not
 * re-decoded bytes: the hub signs the wire text, so a client that decodes and
 * re-encodes with a different alphabet or padding produces different bytes.
 * `sha256(body)` is raw 32 bytes.
 *
 * Enrollment (`IM-ENROLL-V1`) and `device.registered`
 * (`IM-DEVICE-REGISTERED-V1`) are unchanged by V2: they run before a host-bound
 * session exists.
 */
public object Ime1Transcript {
    /** The version bound into every V2 transcript; the hub serves the same in `GET /v1/config`. */
    public const val PROTOCOL_VERSION: Int = 2

    private val SESSION_REQUEST_PREFIX = "IM-SESSION-V2\u0000".toByteArray(Charsets.UTF_8)
    private val SESSION_RESPONSE_PREFIX = "IM-SESSION-V2-SERVER\u0000".toByteArray(Charsets.UTF_8)
    private val HTTP_REQUEST_PREFIX = "IM-REQ-V2\u0000".toByteArray(Charsets.UTF_8)
    private val HTTP_RESPONSE_PREFIX = "IM-RESP-V2\u0000".toByteArray(Charsets.UTF_8)
    private val ENROLL_PREFIX = "IM-ENROLL-V1\u0000".toByteArray(Charsets.UTF_8)
    private val REGISTERED_PREFIX = "IM-DEVICE-REGISTERED-V1\u0000".toByteArray(Charsets.UTF_8)

    /**
     * The hub identity bound into V2 transcripts: `upper-hex(SHA-256(SIK SPKI
     * DER)[:8])`, the same convention Power uses for its own host identity.
     *
     * Computing it from the **pinned** SIK public key means the client never
     * needs a separate `hostId` configuration value — and a pinned key from
     * another hub can never verify a signature from this one.
     */
    public fun hostId(sikPublicKeySpki: ByteArray): String =
        MessageDigest
            .getInstance("SHA-256")
            .digest(sikPublicKeySpki)
            .copyOf(HOST_ID_BYTES)
            .joinToString(separator = "") { byte -> "%02X".format(byte.toInt() and 0xFF) }

    /**
     * Signed by the device's `DIK` (ECDSA P-256 / SHA-256).
     *
     * @param clientEphPubBase64 raw uncompressed P-256 point encoded Base64, or
     *   an empty string in the RSA fallback mode.
     * @param clientNonceBase64 the `clientNonce` string exactly as put in the
     *   control frame / request body.
     */
    public fun sessionRequest(
        hostId: String,
        deviceId: String,
        keyAgreement: String,
        clientEphPubBase64: String,
        clientNonceBase64: String,
        serverKeyId: String,
        clientTimestamp: Long,
    ): ByteArray =
        SESSION_REQUEST_PREFIX +
            Ime1Lp.lpUtf8(hostId) +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(keyAgreement) +
            Ime1Lp.lpUtf8(clientEphPubBase64) +
            Ime1Lp.lpUtf8(clientNonceBase64) +
            Ime1Lp.lpUtf8(serverKeyId) +
            Ime1Lp.u64(clientTimestamp)

    /**
     * Signed by the server's `SIK`. Covers the host, the negotiated algorithms,
     * `dskId`, expiry and all key material — that coverage is what stops a MITM
     * from downgrading the algorithm or injecting a wrapped all-zero master
     * secret (docs/im-sdk-architecture.md §0.2 S2).
     *
     * The same bytes are the HKDF `salt` input (`salt = SHA-256(transcript)`).
     */
    public fun sessionResponse(
        hostId: String,
        sessionId: String,
        dskId: Int,
        deviceId: String,
        serverKeyId: String,
        keyAgreement: String,
        clientEphPubBase64: String,
        serverEphPubBase64: String,
        wrappedMasterSecretBase64: String,
        clientNonceBase64: String,
        serverNonceBase64: String,
        serverTimestamp: Long,
        expiresAt: Long,
    ): ByteArray =
        SESSION_RESPONSE_PREFIX +
            Ime1Lp.lpUtf8(hostId) +
            Ime1Lp.lpUtf8(sessionId) +
            Ime1Lp.u32(dskId) +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(serverKeyId) +
            Ime1Lp.lpUtf8(keyAgreement) +
            Ime1Lp.lpUtf8(clientEphPubBase64) +
            Ime1Lp.lpUtf8(serverEphPubBase64) +
            Ime1Lp.lpUtf8(wrappedMasterSecretBase64) +
            Ime1Lp.lpUtf8(clientNonceBase64) +
            Ime1Lp.lpUtf8(serverNonceBase64) +
            Ime1Lp.u64(serverTimestamp) +
            Ime1Lp.u64(expiresAt)

    /**
     * Signed by the device's `DIK` on every non-session request (submit / sync /
     * ack) against the relay transport.
     *
     * @param nonce the request nonce string exactly as sent in the header.
     */
    public fun request(
        hostId: String,
        deviceId: String,
        method: String,
        path: String,
        body: ByteArray,
        timestamp: Long,
        seq: Long,
        nonce: String,
    ): ByteArray =
        HTTP_REQUEST_PREFIX +
            Ime1Lp.lpUtf8(hostId) +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(method) +
            Ime1Lp.lpUtf8(path) +
            Ime1Lp.lpBytes(sha256(body)) +
            Ime1Lp.u64(timestamp) +
            Ime1Lp.u64(seq) +
            Ime1Lp.lpUtf8(nonce)

    /** Signed by the server's `SIK` for one HTTP response (relay transport). */
    public fun response(
        hostId: String,
        deviceId: String,
        nonce: String,
        status: Int,
        method: String,
        path: String,
        body: ByteArray,
    ): ByteArray =
        HTTP_RESPONSE_PREFIX +
            Ime1Lp.lpUtf8(hostId) +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpUtf8(nonce) +
            Ime1Lp.lpUtf8(method) +
            Ime1Lp.lpUtf8(path) +
            Ime1Lp.u32(status) +
            Ime1Lp.lpBytes(sha256(body))

    /**
     * Signed by the server's `SIK` as the `device.registered` acknowledgement.
     * Covers the server-assigned `uid` so a malicious relay cannot bind the
     * device to a uid of its choosing. Unchanged in V2 (runs before a
     * host-bound session exists).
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
        enroll(
            deviceId = deviceId,
            dikPublicKey = dikPublicKey,
            rsaWrapPublicKey = ByteArray(0),
            enrollmentCode = enrollmentCode,
            nonce = nonce,
            timestamp = timestamp,
        )

    /**
     * Signed by the device's `DIK` during first-time enrollment, binding the
     * optional RSA-2048 wrapping key (`rsaWrapPublicKey`) so a relay cannot swap
     * it with an attacker key during the API 24-30 fallback.
     */
    public fun enroll(
        deviceId: String,
        dikPublicKey: ByteArray,
        rsaWrapPublicKey: ByteArray,
        enrollmentCode: String,
        nonce: ByteArray,
        timestamp: Long,
    ): ByteArray =
        ENROLL_PREFIX +
            Ime1Lp.lpUtf8(deviceId) +
            Ime1Lp.lpBytes(dikPublicKey) +
            Ime1Lp.lpBytes(rsaWrapPublicKey) +
            Ime1Lp.lpUtf8(enrollmentCode) +
            Ime1Lp.lpBytes(nonce) +
            Ime1Lp.u64(timestamp)

    private fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    private const val HOST_ID_BYTES = 8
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
