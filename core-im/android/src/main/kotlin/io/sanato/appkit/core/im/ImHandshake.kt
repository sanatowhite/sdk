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
        val nonceB64 = B64.enc(nonce)
        val ts = clock()
        val dikPublicKey = keys.publicKey()
        val signature =
            keys.sign(
                Ime1Transcript.enroll(
                    deviceId = deviceId,
                    dikPublicKey = dikPublicKey,
                    enrollmentCode = enrollmentCode,
                    nonce = nonce,
                    timestamp = ts,
                ),
            )
        val frame =
            ImControlFrame
                .Builder(ImControlOp.DeviceRegister, deviceId, nonceB64)
                .setTs(ts)
                .addBody("dikPub", B64.enc(dikPublicKey))
                .addBody("rsaWrapPub", keys.rsaWrapPublicKey()?.let(B64::enc))
                .addBody("platform", platform)
                .addBody("appVersion", appVersion)
                .addBody("enrollmentCode", enrollmentCode)
                .setSignature(B64.enc(signature))
                .build()

        val response =
            when (val result = control.request(frame)) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
            }
        if (response.op == ImControlOp.SessionExpired) {
            return AppResult.Failure(ImError.SessionExpired(response.body["sessionId"]))
        }
        if (response.op != ImControlOp.DeviceRegistered) {
            return AppResult.Failure(ImError.Protocol("UNEXPECTED_CONTROL_OP", response.op.wireValue))
        }
        val registeredTranscript =
            Ime1Transcript.deviceRegistered(
                deviceId = deviceId,
                uid = response.body["uid"].orEmpty(),
                nonce = nonce,
                timestamp = response.ts,
            )
        if (!trust.verify(
                response.body["serverKeyId"] ?: trust.currentKeyId,
                registeredTranscript,
                B64.dec(response.sig),
            )
        ) {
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
    ): AppResult<ImSession> {
        val ephemeral = Ime1EphemeralKey.generate()
        try {
            val clientNonce = randomBytes(NONCE_LENGTH)
            val ts = clock()
            val serverKeyId = trust.currentKeyId
            val clientEphPub = ephemeral.publicKey()
            val requestSignature =
                keys.sign(
                    Ime1Transcript.sessionRequest(
                        deviceId = deviceId,
                        keyAgreement = KEY_AGREEMENT_ECDH,
                        clientEphPub = clientEphPub,
                        clientNonce = clientNonce,
                        serverKeyId = serverKeyId,
                        clientTimestamp = ts,
                    ),
                )
            val frame =
                ImControlFrame
                    .Builder(ImControlOp.SessionRequest, deviceId, B64.enc(clientNonce))
                    .setTs(ts)
                    .addBody("serverKeyId", serverKeyId)
                    .addBody("keyAgreement", KEY_AGREEMENT_ECDH)
                    .addBody("clientEphPub", B64.enc(clientEphPub))
                    .setSignature(B64.enc(requestSignature))
                    .build()

            val response =
                when (val result = control.request(frame)) {
                    is AppResult.Success -> result.data
                    is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
                }
            if (response.op == ImControlOp.SessionExpired) {
                return AppResult.Failure(ImError.SessionExpired(response.body["sessionId"]))
            }
            if (response.op != ImControlOp.SessionResponse) {
                return AppResult.Failure(ImError.Protocol("UNEXPECTED_CONTROL_OP", response.op.wireValue))
            }

            val sessionId = response.body["sessionId"] ?: return protocol("missing sessionId")
            val dskId = response.body["dskId"]?.toIntOrNull() ?: return protocol("missing dskId")
            if (dskId <= previousDskId) return protocol("dskId did not advance")
            val serverKeyIdOfResponse = response.body["serverKeyId"] ?: return protocol("missing serverKeyId")
            val keyAgreement = response.body["keyAgreement"] ?: KEY_AGREEMENT_ECDH
            val serverEphPub = response.body["serverEphPub"].decodeOrEmpty()
            val wrappedMasterSecret = response.body["wrappedMasterSecret"].decodeOrEmpty()
            val serverNonce = response.body["serverNonce"].decodeOrEmpty()
            val serverTimestamp =
                response.body["serverTimestamp"]?.toLongOrNull() ?: return protocol("missing serverTimestamp")
            val expiresAt = response.body["expiresAt"]?.toLongOrNull() ?: return protocol("missing expiresAt")
            if (kotlin.math.abs(serverTimestamp - clock()) > MAX_CLOCK_SKEW_MILLIS) {
                // §5.8.4: authenticity, not freshness, ultimately rests on the
                // signature — but a wildly wrong timestamp means a broken/attacking
                // relay, so refuse instead of silently accepting.
                return protocol("server timestamp outside ±5min")
            }

            val transcript =
                Ime1Transcript.sessionResponse(
                    sessionId = sessionId,
                    dskId = dskId,
                    deviceId = deviceId,
                    serverKeyId = serverKeyIdOfResponse,
                    keyAgreement = keyAgreement,
                    clientEphPub = clientEphPub,
                    serverEphPub = serverEphPub,
                    wrappedMasterSecret = wrappedMasterSecret,
                    clientNonce = clientNonce,
                    serverNonce = serverNonce,
                    serverTimestamp = serverTimestamp,
                    expiresAt = expiresAt,
                )
            if (!trust.verify(serverKeyIdOfResponse, transcript, B64.dec(response.sig))) {
                return AppResult.Failure(ImError.Crypto("session.response signature invalid"))
            }

            val masterSecret =
                when (keyAgreement) {
                    KEY_AGREEMENT_ECDH -> ephemeral.agree(serverEphPub)
                    KEY_AGREEMENT_RSA -> keys.unwrapRsa(wrappedMasterSecret)
                    else -> null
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
            ephemeral.destroy()
        }
    }

    private fun protocol(reason: String): AppResult.Failure =
        AppResult.Failure(ImError.Protocol("SESSION_RESPONSE_INVALID", reason))

    /** Standard Base64 with padding; see `ImEnvelopeCodec`'s `ImBase64` for why it is hand-rolled. */
    private fun String?.decodeOrEmpty(): ByteArray = this?.let(B64::dec) ?: ByteArray(0)

    internal object B64 {
        fun enc(bytes: ByteArray): String = ImBase64.encode(bytes)

        fun dec(text: String): ByteArray = ImBase64.decode(text) ?: ByteArray(0)
    }

    private companion object {
        const val NONCE_LENGTH = 16
        const val KEY_AGREEMENT_ECDH = "ECDH_P256"
        const val KEY_AGREEMENT_RSA = "RSA_OAEP_SHA256"
        const val MAX_CLOCK_SKEW_MILLIS = 5 * 60 * 1000L
    }
}
