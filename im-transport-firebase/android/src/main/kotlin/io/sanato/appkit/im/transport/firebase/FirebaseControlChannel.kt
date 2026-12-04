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
 * app  PUT  /handshake_req/{uid}/{nonce}   = control frame JSON
 * server               reads it, validates the enrollment code + DIK signature
 * server PUT /handshake_res/{uid}/{nonce}  = signed response frame
 * app  GET  /handshake_res/{uid}/{nonce}   (poll), then DELETE it
 * ```
 *
 * The response **must carry the same nonce** and an op that is a legal answer to
 * the request; anything else in that subtree is ignored. The response itself is
 * then signature-verified by `ImHandshake` with the pinned SIK key — this class
 * only does correlation, never trust.
 */
public class FirebaseControlChannel(
    private val config: FirebaseTransportConfig,
    private val driver: FirebaseRelayDriver,
    private val pollIntervalMillis: Long = 500L,
) : ImControlChannel {
    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
    ): AppResult<ImControlFrame> {
        val expected = expectedResponses(frame.op)
        if (expected.isEmpty()) {
            return AppResult.Failure(ImError.Protocol("NOT_A_REQUEST_OP", frame.op.wireValue))
        }
        val requestPath = "${config.handshakeReqRoot.trimStart('/')}/${frame.nonce}"
        when (val put = driver.put(requestPath, ImControlCodec.encode(frame))) {
            is AppResult.Success -> Unit
            is AppResult.Failure -> return AppResult.Failure(put.error.asImError())
        }

        val responsePath = "${config.handshakeResRoot.trimStart('/')}/${frame.nonce}"
        val attempts = (timeoutMillis / pollIntervalMillis).coerceAtLeast(1L).toInt()
        repeat(attempts) {
            delay(pollIntervalMillis)
            when (val read = driver.read(responsePath)) {
                is AppResult.Success -> {
                    val json = read.data ?: return@repeat
                    val response =
                        ImControlCodec.decode(json)
                            ?: return AppResult.Failure(ImError.Protocol("CONTROL_RESPONSE_INVALID"))
                    if (response.nonce != frame.nonce) return@repeat
                    if (response.op !in expected) return@repeat
                    if (response.targetDeviceId.isNotEmpty() && response.targetDeviceId != frame.deviceId) {
                        return@repeat
                    }
                    // Consume it: leaving it behind would make a replay of the same
                    // nonce look like a fresh answer.
                    driver.delete(responsePath)
                    return AppResult.Success(response)
                }

                is AppResult.Failure -> {
                    val error = read.error.asImError()
                    if (!error.retryable) return AppResult.Failure(error)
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
}
