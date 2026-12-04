package io.sanato.appkit.im.transport.slack

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImControlChannel
import io.sanato.appkit.core.im.ImControlCodec
import io.sanato.appkit.core.im.ImControlFrame
import io.sanato.appkit.core.im.ImControlOp
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.asImError
import kotlinx.coroutines.delay

/**
 * Control channel over a dedicated Slack channel (`#im-control`).
 *
 * There is no public HTTPS entry in the personal setup, so enrollment and the
 * DSK handshake are **asynchronous**: the app posts a `im.control.v1` frame, the
 * server reads it (Socket Mode / polling), and writes the response frame back to
 * the same channel. The app correlates by `(nonce, expected op)` — nothing else
 * in that channel is allowed to satisfy a request
 * (docs/im-sdk-architecture.md §5.3.1).
 *
 * The timeout is expressed in **poll attempts**, not wall-clock time: that makes
 * it deterministic under `runTest`'s virtual clock, and on a device it is
 * equivalent because each attempt sleeps one poll interval.
 */
public class SlackControlChannel(
    private val config: SlackTransportConfig,
    private val api: SlackApi,
) : ImControlChannel {
    /**
     * Production constructor: builds the OkHttp-backed [SlackApi] internally, so
     * the host never sees an `OkHttpClient` (ADR 0011).
     */
    public constructor(
        config: SlackTransportConfig,
        credentials: SlackCredentialProvider,
    ) : this(config, SlackWebApi(credentials = credentials))

    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
    ): AppResult<ImControlFrame> = request(frame, timeoutMillis) { true }

    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
        accept: (ImControlFrame) -> Boolean,
    ): AppResult<ImControlFrame> {
        val text = ImControlCodec.encode(frame)
        if (text.length > config.maxTextLength) {
            return AppResult.Failure(ImError.ContentTooLarge(config.maxTextLength.toLong(), text.length.toLong()))
        }
        val expected = expectedResponses(frame.op)
        if (expected.isEmpty()) {
            return AppResult.Failure(ImError.Protocol("NOT_A_REQUEST_OP", frame.op.wireValue))
        }

        var cursor: String? = null
        when (val posted = api.postMessage(config.controlChannelId, text, CONTROL_EVENT_TYPE, metadataOf(frame))) {
            is AppResult.Success -> cursor = posted.data
            is AppResult.Failure -> return AppResult.Failure(posted.error.asImError())
        }

        val attempts = (timeoutMillis / config.controlPollIntervalMillis).coerceAtLeast(1L).toInt()
        repeat(attempts) {
            delay(config.controlPollIntervalMillis)
            when (val page = api.history(config.controlChannelId, cursor, CONTROL_HISTORY_LIMIT)) {
                is AppResult.Success -> {
                    page.data
                        .sortedBy { it.ts.asSlackTs() }
                        .forEach { message ->
                            if (cursor == null || message.ts.asSlackTs() > cursor!!.asSlackTs()) cursor = message.ts
                            val response = message.text?.let(ImControlCodec::decode) ?: return@forEach
                            if (response.nonce != frame.nonce) return@forEach
                            if (response.op !in expected) return@forEach
                            if (response.targetDeviceId.isNotEmpty() && response.targetDeviceId != frame.deviceId) {
                                return@forEach
                            }
                            if (!accept(response)) return@forEach
                            return AppResult.Success(response)
                        }
                }

                is AppResult.Failure -> {
                    val error = page.error.asImError()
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

    private fun metadataOf(frame: ImControlFrame): Map<String, String> =
        buildMap {
            put("op", frame.op.wireValue)
            put("nonce", frame.nonce)
            put("did", frame.deviceId)
            put("to_did", frame.targetDeviceId)
        }

    private companion object {
        const val CONTROL_EVENT_TYPE = "im_sdk_control"
        const val CONTROL_HISTORY_LIMIT = 50
    }
}
