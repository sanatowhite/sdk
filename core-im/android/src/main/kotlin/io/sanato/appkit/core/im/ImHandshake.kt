package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.crypto.ImDeviceKeyStore
import io.sanato.appkit.core.im.crypto.Ime1EphemeralKey
import io.sanato.appkit.core.im.crypto.Ime1KeySchedule
import io.sanato.appkit.core.im.crypto.Ime1Transcript
import java.security.SecureRandom

/**
 * Device enrollment + DSK handshake over the carrier's control channel
 * (docs/im-sdk-architecture.md §5.3.1).
 *
 * There is **no app login** in v1: the device presents a one-time enrollment
 * code plus its `DIK` public key, and the server answers with a short-lived
 * signed session response. After that the `DIK` is the device identity and the
 * code is never used again (`im-auth-without-app-auth.md` §3).
 *
 * Security invariants this class enforces — each one maps to a review finding:
 * - The server response signature covers algorithm ids, `dskId`, `expiresAt` and
 *   the key material, and is verified with the **pinned** [ImServerTrust] key.
 *   A missing/unknown `serverKeyId` fails closed; nothing is ever downgraded
 *   (S2/S3).
 * - `dskId` must strictly increase, so a replayed old response cannot roll the
 *   client back to a compromised session (S2).
 * - The ephemeral private key is destroyed before returning, even on failure.
 *
 * Control-frame body keys are the normative v1 contract (README:
 * "控制帧 body 字段") — the server implementation must reproduce them.
 */
public class ImHandshake(
    private val control: ImControlChannel,
    private val keys: ImDeviceKeyStore,
    private val trust: ImServerTrust,
    private val clock: () -> Long = System::currentTimeMillis,
    private val randomBytes: (
        Int,
    ) -> ByteArray = { size -> SecureRandom().let { ByteArray(size).also(it::nextBytes) } },
) {
    /**
     * One-time registration. Returns the established session so the caller does
     * not need a second round-trip on first launch.
     */
    public suspend fun register(
        deviceId: String,
        enrollmentCode: String,
        platform: String,
        appVersion: String,
    ): AppResult<ImSession> {
        val nonce = randomBytes(NONCE_LENGTH)
        // URL-safe Base64 without padding: safe as a Firebase RTDB path segment.
        val nonceWire = ImBase64.encodeUrlNoPad(nonce)
        val ts = clock()
        val dikPublicKey = keys.publicKey()
        val rsaWrapPublicKey = keys.rsaWrapPublicKey()
        val signature =
            keys.sign(
                Ime1Transcript.enroll(
                    deviceId = deviceId,
                    dikPublicKey = dikPublicKey,
                    rsaWrapPublicKey = rsaWrapPublicKey ?: ByteArray(0),
                    enrollmentCode = enrollmentCode,
                    nonce = nonce,
                    timestamp = ts,
                ),
            )
        val frame =
            ImControlFrame
                .Builder(ImControlOp.DeviceRegister, deviceId, nonceWire)
                .setTs(ts)
                .addBody("dikPub", B64.enc(dikPublicKey))
                .addBody("rsaWrapPub", rsaWrapPublicKey?.let(B64::enc))
                .addBody("platform", platform)
                .addBody("appVersion", appVersion)
                .addBody("enrollmentCode", enrollmentCode)
                .setSignature(B64.enc(signature))
                .build()

        val response =
            when (
                val result =
                    control.request(frame) { candidate ->
                        isValidRegisterResponse(candidate, deviceId, nonce, nonceWire)
                    }
            ) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
            }
        if (response.op == ImControlOp.SessionExpired) {
            return AppResult.Failure(ImError.SessionExpired(response.body["sessionId"]))
        }
        if (response.op != ImControlOp.DeviceRegistered) {
            return AppResult.Failure(ImError.Protocol("UNEXPECTED_CONTROL_OP", response.op.wireValue))
        }
        if (response.nonce != nonceWire) {
            return protocol("device.registered nonce mismatch")
        }
        if (kotlin.math.abs(response.ts - clock()) > MAX_CLOCK_SKEW_MILLIS) {
            return protocol("device.registered timestamp outside ±5min")
        }
        val sigBytes = B64.decStrict(response.sig) ?: return protocol("device.registered invalid signature encoding")
        val registeredTranscript =
            Ime1Transcript.deviceRegistered(
                deviceId = deviceId,
                uid = response.body["uid"].orEmpty(),
                nonce = nonce,
                timestamp = response.ts,
            )
        val keyId = response.body["serverKeyId"] ?: return protocol("missing serverKeyId")
        if (!trust.verify(keyId, registeredTranscript, sigBytes)) {
            return AppResult.Failure(ImError.Crypto("device.registered signature invalid"))
        }
        return establish(deviceId)
    }

    /**
     * Cold-start handshake. `previousDskId` lets the client reject a response
     * that would roll the key id back.
     */
    public suspend fun establish(
        deviceId: String,
        previousDskId: Int = 0,
    ): AppResult<ImSession> = establish(deviceId, previousDskId, useRsaFallback = false)

    /**
     * Cold-start handshake with explicit selection of the API 24-30 RSA-OAEP
     * fallback (`useRsaFallback = true`).
     */
    public suspend fun establish(
        deviceId: String,
        previousDskId: Int = 0,
        useRsaFallback: Boolean,
    ): AppResult<ImSession> {
        val requestedAgreement = if (useRsaFallback) KEY_AGREEMENT_RSA else KEY_AGREEMENT_ECDH
        if (useRsaFallback && keys.rsaWrapPublicKey() == null) {
            return AppResult.Failure(ImError.Crypto("RSA fallback requested but rsaWrapPublicKey unavailable"))
        }
        val ephemeral = if (useRsaFallback) null else Ime1EphemeralKey.generate()
        try {
            val clientNonce = randomBytes(NONCE_LENGTH)
            val clientNonceWire = ImBase64.encodeUrlNoPad(clientNonce)
            val ts = clock()
            val serverKeyId = trust.currentKeyId
            // The wire field is the 65-byte X9.63 point, not SPKI DER: im-hub rejects anything else
            // (`clientEphPub must be base64 65-byte X9.63`) before it even verifies the signature.
            val clientEphPub = ephemeral?.publicKeyX963() ?: ByteArray(0)
            // The wire strings are what the transcript covers — never the decoded
            // bytes. The hub signs the Base64 text it received.
            val clientEphPubWire = if (clientEphPub.isEmpty()) "" else B64.enc(clientEphPub)
            val requestSignature =
                keys.sign(
                    Ime1Transcript.sessionRequest(
                        hostId = trust.hostId,
                        deviceId = deviceId,
                        keyAgreement = requestedAgreement,
                        clientEphPubBase64 = clientEphPubWire,
                        clientNonceBase64 = clientNonceWire,
                        serverKeyId = serverKeyId,
                        clientTimestamp = ts,
                    ),
                )
            val frame =
                ImControlFrame
                    .Builder(ImControlOp.SessionRequest, deviceId, clientNonceWire)
                    .setTs(ts)
                    .addBody("serverKeyId", serverKeyId)
                    .addBody("keyAgreement", requestedAgreement)
                    .addBody("clientEphPub", clientEphPubWire)
                    .setSignature(B64.enc(requestSignature))
                    .build()

            val response =
                when (
                    val result =
                        control.request(frame) { candidate ->
                            isValidSessionResponse(
                                candidate = candidate,
                                deviceId = deviceId,
                                previousDskId = previousDskId,
                                requestedAgreement = requestedAgreement,
                                clientEphPubBase64 = clientEphPubWire,
                                clientNonceWire = clientNonceWire,
                            )
                        }
                ) {
                    is AppResult.Success -> result.data
                    is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
                }
            if (response.op == ImControlOp.SessionExpired) {
                return AppResult.Failure(ImError.SessionExpired(response.body["sessionId"]))
            }
            if (response.op != ImControlOp.SessionResponse) {
                return AppResult.Failure(ImError.Protocol("UNEXPECTED_CONTROL_OP", response.op.wireValue))
            }
            if (response.nonce != clientNonceWire) {
                return protocol("session.response nonce mismatch")
            }

            val sessionId =
                response.body["sessionId"]?.takeIf { it.isNotEmpty() } ?: return protocol("missing sessionId")
            val dskId = response.body["dskId"]?.toIntOrNull() ?: return protocol("missing dskId")
            if (dskId <= previousDskId) return protocol("dskId did not advance")
            val hostIdOfResponse =
                response.body["hostId"]?.takeIf { it.isNotEmpty() } ?: return protocol("missing hostId")
            if (hostIdOfResponse != trust.hostId) {
                return protocol("hostId mismatch: expected ${trust.hostId} got $hostIdOfResponse")
            }
            val serverKeyIdOfResponse =
                response.body["serverKeyId"]?.takeIf { it.isNotEmpty() } ?: return protocol("missing serverKeyId")
            val keyAgreement =
                response.body["keyAgreement"]?.takeIf { it.isNotEmpty() } ?: return protocol("missing keyAgreement")
            if (keyAgreement != requestedAgreement) {
                return protocol("keyAgreement mismatch: requested=$requestedAgreement got=$keyAgreement")
            }
            val serverEphPubWire = response.body["serverEphPub"].orEmpty()
            val serverEphPub = serverEphPubWire.decodeStrictOrEmpty() ?: return protocol("invalid serverEphPub base64")
            val wrappedMasterSecretWire = response.body["wrappedMasterSecret"].orEmpty()
            val wrappedMasterSecret =
                wrappedMasterSecretWire.decodeStrictOrEmpty()
                    ?: return protocol("invalid wrappedMasterSecret base64")
            val serverNonceWire = response.body["serverNonce"].orEmpty()
            val serverNonce = serverNonceWire.decodeStrictOrEmpty() ?: return protocol("invalid serverNonce base64")
            if (serverNonce.size < NONCE_LENGTH) {
                return protocol("serverNonce too short")
            }
            val serverTimestamp =
                response.body["serverTimestamp"]?.toLongOrNull() ?: return protocol("missing serverTimestamp")
            val expiresAt = response.body["expiresAt"]?.toLongOrNull() ?: return protocol("missing expiresAt")
            val now = clock()
            if (kotlin.math.abs(serverTimestamp - now) > MAX_CLOCK_SKEW_MILLIS) {
                return protocol("server timestamp outside ±5min")
            }
            if (expiresAt <= serverTimestamp || expiresAt <= now) {
                return protocol("session already expired")
            }
            val sigBytes = B64.decStrict(response.sig) ?: return protocol("invalid signature base64")

            val transcript =
                Ime1Transcript.sessionResponse(
                    hostId = hostIdOfResponse,
                    sessionId = sessionId,
                    dskId = dskId,
                    deviceId = deviceId,
                    serverKeyId = serverKeyIdOfResponse,
                    keyAgreement = keyAgreement,
                    clientEphPubBase64 = clientEphPubWire,
                    serverEphPubBase64 = serverEphPubWire,
                    wrappedMasterSecretBase64 = wrappedMasterSecretWire,
                    clientNonceBase64 = clientNonceWire,
                    serverNonceBase64 = serverNonceWire,
                    serverTimestamp = serverTimestamp,
                    expiresAt = expiresAt,
                )
            if (!trust.verify(serverKeyIdOfResponse, transcript, sigBytes)) {
                return AppResult.Failure(ImError.Crypto("session.response signature invalid"))
            }

            val masterSecret =
                when (keyAgreement) {
                    KEY_AGREEMENT_ECDH -> {
                        if (serverEphPub.isEmpty()) return protocol("missing serverEphPub for ECDH")
                        ephemeral?.agree(serverEphPub)
                    }

                    KEY_AGREEMENT_RSA -> {
                        if (wrappedMasterSecret.isEmpty()) return protocol("missing wrappedMasterSecret for RSA")
                        keys.unwrapRsa(wrappedMasterSecret)
                    }

                    else -> {
                        null
                    }
                } ?: return AppResult.Failure(ImError.Crypto("key agreement failed"))

            val sessionKeys =
                try {
                    Ime1KeySchedule.derive(
                        masterSecret = masterSecret,
                        transcript = transcript,
                        deviceId = deviceId,
                        sessionId = sessionId,
                        dskId = dskId,
                    )
                } finally {
                    masterSecret.fill(0)
                }
            return AppResult.Success(
                ImSession(
                    deviceId = deviceId,
                    sessionId = sessionId,
                    dskId = dskId,
                    serverKeyId = serverKeyIdOfResponse,
                    expiresAtMillis = expiresAt,
                    keys = sessionKeys,
                ),
            )
        } finally {
            ephemeral?.destroy()
        }
    }

    private fun isValidRegisterResponse(
        candidate: ImControlFrame,
        deviceId: String,
        nonce: ByteArray,
        nonceWire: String,
    ): Boolean {
        if (candidate.nonce != nonceWire) return false
        if (candidate.op == ImControlOp.SessionExpired) return true
        if (candidate.op != ImControlOp.DeviceRegistered) return false
        val keyId = candidate.body["serverKeyId"] ?: return false
        val sigBytes = B64.decStrict(candidate.sig) ?: return false
        val transcript =
            Ime1Transcript.deviceRegistered(
                deviceId = deviceId,
                uid = candidate.body["uid"].orEmpty(),
                nonce = nonce,
                timestamp = candidate.ts,
            )
        return trust.verify(keyId, transcript, sigBytes)
    }

    private fun isValidSessionResponse(
        candidate: ImControlFrame,
        deviceId: String,
        previousDskId: Int,
        requestedAgreement: String,
        clientEphPubBase64: String,
        clientNonceWire: String,
    ): Boolean {
        if (candidate.nonce != clientNonceWire) return false
        if (candidate.op == ImControlOp.SessionExpired) return true
        if (candidate.op != ImControlOp.SessionResponse) return false
        val hostId = candidate.body["hostId"]?.takeIf { it.isNotEmpty() } ?: return false
        if (hostId != trust.hostId) return false
        val sessionId = candidate.body["sessionId"]?.takeIf { it.isNotEmpty() } ?: return false
        val dskId = candidate.body["dskId"]?.toIntOrNull() ?: return false
        if (dskId <= previousDskId) return false
        val serverKeyId = candidate.body["serverKeyId"]?.takeIf { it.isNotEmpty() } ?: return false
        val keyAgreement = candidate.body["keyAgreement"] ?: return false
        if (keyAgreement != requestedAgreement) return false
        val serverEphPubWire = candidate.body["serverEphPub"].orEmpty()
        if (serverEphPubWire.decodeStrictOrEmpty() == null) return false
        val wrappedMasterSecretWire = candidate.body["wrappedMasterSecret"].orEmpty()
        if (wrappedMasterSecretWire.decodeStrictOrEmpty() == null) return false
        val serverNonceWire = candidate.body["serverNonce"].orEmpty()
        if (serverNonceWire.decodeStrictOrEmpty() == null) return false
        val serverTimestamp = candidate.body["serverTimestamp"]?.toLongOrNull() ?: return false
        val expiresAt = candidate.body["expiresAt"]?.toLongOrNull() ?: return false
        val sigBytes = B64.decStrict(candidate.sig) ?: return false
        val transcript =
            Ime1Transcript.sessionResponse(
                hostId = hostId,
                sessionId = sessionId,
                dskId = dskId,
                deviceId = deviceId,
                serverKeyId = serverKeyId,
                keyAgreement = keyAgreement,
                clientEphPubBase64 = clientEphPubBase64,
                serverEphPubBase64 = serverEphPubWire,
                wrappedMasterSecretBase64 = wrappedMasterSecretWire,
                clientNonceBase64 = clientNonceWire,
                serverNonceBase64 = serverNonceWire,
                serverTimestamp = serverTimestamp,
                expiresAt = expiresAt,
            )
        return trust.verify(serverKeyId, transcript, sigBytes)
    }

    private fun protocol(reason: String): AppResult.Failure =
        AppResult.Failure(ImError.Protocol("SESSION_RESPONSE_INVALID", reason))

    private fun String?.decodeStrictOrEmpty(): ByteArray? =
        if (this.isNullOrEmpty()) ByteArray(0) else B64.decStrict(this)

    internal object B64 {
        fun enc(bytes: ByteArray): String = ImBase64.encode(bytes)

        fun dec(text: String): ByteArray = ImBase64.decodeUrlOrStd(text) ?: ByteArray(0)

        fun decStrict(text: String): ByteArray? = if (text.isEmpty()) null else ImBase64.decodeUrlOrStd(text)
    }

    private companion object {
        const val NONCE_LENGTH = 16
        const val KEY_AGREEMENT_ECDH = "ECDH_P256"
        const val KEY_AGREEMENT_RSA = "RSA_OAEP_SHA256"
        const val MAX_CLOCK_SKEW_MILLIS = 5 * 60 * 1000L
    }
}
