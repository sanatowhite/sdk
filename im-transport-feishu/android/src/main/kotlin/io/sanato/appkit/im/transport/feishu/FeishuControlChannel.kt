package io.sanato.appkit.im.transport.feishu

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImControlChannel
import io.sanato.appkit.core.im.ImControlCodec
import io.sanato.appkit.core.im.ImControlFrame
import io.sanato.appkit.core.im.ImControlOp
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.asImError
import kotlinx.coroutines.delay

/**
 * Control channel over a dedicated Feishu chat.
 *
 * There is no public HTTPS entry in the personal setup, so enrollment and the
 * DSK handshake are **asynchronous**: the app posts an `im.control.v1` frame as a
 * plain text message, the server reads the chat (polling / event subscription),
 * and writes the response frame back as another text message. The app correlates
 * by `(nonce, expected op)` — nothing else in that chat is allowed to satisfy a
 * request (docs/im-sdk-architecture.md §5.3.1).
 *
 * The timeout is expressed in **poll attempts**, not wall-clock time: that makes
 * it deterministic under `runTest`'s virtual clock, and on a device it is
 * equivalent because each attempt sleeps one poll interval.
 *
 * Unlike Slack, Feishu has no message-metadata field, so the frame JSON *is* the
 * whole message: a control frame that is mistaken for an envelope (or vice versa)
 * is impossible by construction — the two codecs check different `type` fields.
 */
public class FeishuControlChannel(
    private val config: FeishuTransportConfig,
    private val api: FeishuApi,
) : ImControlChannel {
    /**
     * Production constructor: builds the OkHttp-backed [FeishuApi] internally,
     * so the host never sees an `OkHttpClient` (ADR 0011).
     */
    public constructor(
        config: FeishuTransportConfig,
        credentials: FeishuCredentialProvider,
    ) : this(config, FeishuOpenApi(credentials = credentials))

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

        // Start one second before the request's own timestamp so a response that
        // lands in the same second as the post is not filtered out by the
        // inclusive `start_time` (dedupe here is by nonce, not by message id).
        val requestSecond = (frame.ts / 1_000L).takeIf { frame.ts > 0L }
        var cursor = requestSecond?.minus(1L)
        when (
            val posted =
                api.sendText(
                    config.controlChatId,
                    text,
                    uuid = frame.nonce.take(FeishuApi.MAX_UUID_LENGTH),
                )
        ) {
            is AppResult.Success -> Unit
            is AppResult.Failure -> return AppResult.Failure(posted.error.asImError())
        }

        val attempts = (timeoutMillis / config.controlPollIntervalMillis).coerceAtLeast(1L).toInt()
        repeat(attempts) {
            delay(config.controlPollIntervalMillis)
            when (val page = api.history(config.controlChatId, cursor, CONTROL_HISTORY_LIMIT)) {
                is AppResult.Success -> {
                    page.data
                        .sortedBy { it.createTimeMillis }
                        .forEach { message ->
                            if (message.createTimeMillis > 0L) {
                                val second = message.createTimeMillis / 1_000L
                                val current = cursor
                                if (current == null || second > current) cursor = second
                            }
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

    private companion object {
        const val CONTROL_HISTORY_LIMIT = 50
    }
}
