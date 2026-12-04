package io.sanato.appkit.im.transport.firebase

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImControlChannel
import io.sanato.appkit.core.im.ImControlCodec
import io.sanato.appkit.core.im.ImControlFrame
import io.sanato.appkit.core.im.ImControlOp
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.asImError
import kotlinx.coroutines.delay

/**
 * Control channel over RTDB handshake paths (docs/im-sdk-architecture.md §5.3.1,
 * §7.6.3):
 *
 * ```
 * app    PUT /handshake_req/{uid}/{nonce}  = control frame JSON
 * server     reads it, validates enrollment code + DIK signature, deletes req
 * server PUT /handshake_res/{uid}/{nonce}  = SIK-signed response frame
 * app    GET /handshake_res/{uid}/{nonce}  (poll); server GC cleans up res
 * ```
 *
 * Notice the client does **not** delete `/handshake_res`: RTDB Security Rules
 * set `".write": false` on `handshake_res` so only the Admin SDK can write or
 * clean it up.
 */
public class FirebaseControlChannel(
    private val config: FirebaseTransportConfig,
    private val driver: FirebaseRelayDriver,
    private val pollIntervalMillis: Long = 500L,
) : ImControlChannel {
    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
    ): AppResult<ImControlFrame> = request(frame, timeoutMillis) { true }

    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
        accept: (ImControlFrame) -> Boolean,
    ): AppResult<ImControlFrame> {
        val expected = expectedResponses(frame.op)
        if (expected.isEmpty()) {
            return AppResult.Failure(ImError.Protocol("NOT_A_REQUEST_OP", frame.op.wireValue))
        }
        val safeKey =
            sanitizeKey(frame.nonce)
                ?: return AppResult.Failure(
                    ImError.Protocol("INVALID_RTDB_KEY", "nonce contains illegal RTDB characters"),
                )

        val requestPath = "${config.handshakeReqRoot.trimStart('/')}/$safeKey"
        when (val put = driver.put(requestPath, ImControlCodec.encode(frame))) {
            is AppResult.Success -> Unit
            is AppResult.Failure -> return AppResult.Failure(put.error.asImError())
        }

        val responsePath = "${config.handshakeResRoot.trimStart('/')}/$safeKey"
        val attempts = (timeoutMillis / pollIntervalMillis).coerceAtLeast(1L).toInt()
        repeat(attempts) {
            delay(pollIntervalMillis)
            when (val read = driver.read(responsePath)) {
                is AppResult.Success -> {
                    val json = read.data ?: return@repeat
                    val response = ImControlCodec.decode(json) ?: return@repeat
                    if (response.nonce != frame.nonce) return@repeat
                    if (response.op !in expected) return@repeat
                    if (response.targetDeviceId.isNotEmpty() && response.targetDeviceId != frame.deviceId) {
                        return@repeat
                    }
                    if (!accept(response)) return@repeat
                    return AppResult.Success(response)
                }

                is AppResult.Failure -> {
                    val error = read.error.asImError()
                    if (error is ImError.RateLimited) {
                        delay(error.retryAfterMillis)
                    } else if (!error.retryable) {
                        return AppResult.Failure(error)
                    }
                }
            }
        }
        return AppResult.Failure(ImError.Protocol("CONTROL_TIMEOUT", frame.op.wireValue))
    }

    private fun expectedResponses(op: ImControlOp): Set<ImControlOp> =
        when (op) {
            ImControlOp.DeviceRegister -> setOf(ImControlOp.DeviceRegistered, ImControlOp.SessionExpired)
            ImControlOp.SessionRequest -> setOf(ImControlOp.SessionResponse, ImControlOp.SessionExpired)
            ImControlOp.DeviceRotate -> setOf(ImControlOp.DeviceRegistered, ImControlOp.SessionExpired)
            ImControlOp.SyncPull -> setOf(ImControlOp.SyncPage)
            else -> emptySet()
        }

    /**
     * Rejects RTDB-illegal key characters (`.`, `$`, `#`, `[`, `]`, `/`) so a
     * standard-Base64 nonce with `/` can never split `/handshake_req/{uid}/{nonce}`
     * into a deeper path and fail Security Rules silently.
     */
    private fun sanitizeKey(raw: String): String? {
        if (raw.isEmpty()) return null
        if (raw.any { it in ILLEGAL_RTDB_KEY_CHARS }) return null
        return raw
    }

    private companion object {
        const val ILLEGAL_RTDB_KEY_CHARS = ".$#[]/"
    }
}
