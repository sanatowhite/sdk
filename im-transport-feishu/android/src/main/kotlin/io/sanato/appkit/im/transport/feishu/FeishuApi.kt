package io.sanato.appkit.im.transport.feishu

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImError

/**
 * The slice of the Feishu open platform this transport needs.
 *
 * Deliberately an interface taking plain types: no OkHttp/Retrofit type may leak
 * into the module's public API (ADR 0009 / ADR 0011), and tests can substitute a
 * fake without a socket.
 *
 * v1 uses three endpoints only:
 * - `POST /open-apis/auth/v3/tenant_access_token/internal` (auth, in [FeishuOpenApi])
 * - `POST /open-apis/im/v1/messages?receive_id_type=chat_id` (uplink)
 * - `GET  /open-apis/im/v1/messages?container_id_type=chat&…` (downlink polling)
 *
 * Message edit / recall / reactions / threads belong to the server-side channel
 * adapter (docs/im-sdk-architecture.md §7.5) and stay out of the client pipeline
 * until Phase 3 — adding them here with no caller would be untested dead code.
 */
public interface FeishuApi {
    /**
     * `POST /open-apis/im/v1/messages` with `msg_type=text`.
     *
     * @param uuid Feishu's own idempotency key: the same `uuid` may only create
     *   one message within an hour, so the transport passes the envelope's
     *   `clientMessageId` and a retried post cannot duplicate. Feishu rejects a
     *   `uuid` longer than 50 characters, hence the length check in
     *   [FeishuTransport.send].
     * @return the Feishu `message_id` (`om_…`), an opaque string identity.
     */
    public suspend fun sendText(
        chatId: String,
        text: String,
        uuid: String? = null,
    ): AppResult<String>

    /**
     * One or more pages of `GET /open-apis/im/v1/messages`, flattened oldest
     * first.
     *
     * @param startTimeSeconds **inclusive** lower bound, in **seconds** (Feishu's
     *   `start_time` unit). The transport passes the second of the last message
     *   it has seen and dedupes by `message_id`, because an inclusive bound
     *   re-delivers everything created in that same second.
     * @param limit `page_size`, 1..[MAX_PAGE_SIZE].
     */
    public suspend fun history(
        chatId: String,
        startTimeSeconds: Long?,
        limit: Int = MAX_PAGE_SIZE,
    ): AppResult<List<FeishuMessage>>

    /** `GET /open-apis/bot/v3/info` — proves the token and the bot capability are live. */
    public suspend fun botInfo(): AppResult<FeishuBot>

    public companion object {
        /**
         * Our own ceiling for one `content` string. Feishu's text body limit is
         * 150 KB, but card / rich-text bodies are capped at 30 KB and we keep the
         * envelope JSON in the same safe band rather than testing the edge.
         */
        public const val MAX_TEXT_LENGTH: Int = 30_000

        /** `GET /im/v1/messages` `page_size` upper bound. */
        public const val MAX_PAGE_SIZE: Int = 50

        /** Feishu's `uuid` field: at most 50 characters. */
        public const val MAX_UUID_LENGTH: Int = 50
    }
}

/** Minimal Feishu message shape. `message_id`/`create_time` stay `String` on the wire (§7.5 坑). */
public class FeishuMessage private constructor(
    public val messageId: String,
    public val text: String?,
    public val msgType: String?,
    public val createTimeMillis: Long,
    public val senderId: String?,
    public val senderType: String?,
    public val deleted: Boolean,
) {
    public class Builder(
        private val messageId: String,
    ) {
        private var text: String? = null
        private var msgType: String? = null
        private var createTimeMillis: Long = 0L
        private var senderId: String? = null
        private var senderType: String? = null
        private var deleted: Boolean = false

        public fun setText(value: String?): Builder = apply { text = value }

        public fun setMsgType(value: String?): Builder = apply { msgType = value }

        public fun setCreateTimeMillis(value: Long): Builder = apply { createTimeMillis = value }

        public fun setSender(
            id: String?,
            type: String?,
        ): Builder =
            apply {
                senderId = id
                senderType = type
            }

        public fun setDeleted(value: Boolean): Builder = apply { deleted = value }

        public fun build(): FeishuMessage =
            FeishuMessage(messageId, text, msgType, createTimeMillis, senderId, senderType, deleted)
    }

    override fun toString(): String =
        "FeishuMessage(id=$messageId, type=$msgType, sender=$senderType, deleted=$deleted)"
}

/** `GET /open-apis/bot/v3/info` result — the tenant's bot identity, not the user's. */
public class FeishuBot private constructor(
    public val appName: String?,
    public val openId: String?,
    public val tenantKey: String?,
) {
    public class Builder {
        private var appName: String? = null
        private var openId: String? = null
        private var tenantKey: String? = null

        public fun setAppName(value: String?): Builder = apply { appName = value }

        public fun setOpenId(value: String?): Builder = apply { openId = value }

        public fun setTenantKey(value: String?): Builder = apply { tenantKey = value }

        public fun build(): FeishuBot = FeishuBot(appName, openId, tenantKey)
    }
}

/**
 * Maps a Feishu `code` (non-zero) to the IM error hierarchy
 * (docs/im-sdk-architecture.md §7.5 error table).
 *
 * Feishu always answers **HTTP 200** with a `code` field for business errors;
 * only a real transport/auth failure produces a non-2xx, plus `429` for the
 * per-app frequency limit.
 */
internal fun feishuError(
    code: Int,
    message: String,
    chatId: String,
): ImError =
    when (code) {
        // Tenant token missing/expired/revoked: retrying with the same token cannot work.
        99991661, 99991663, 99991664, 99991665, 99991668 -> ImError.NotAuthenticated()

        // Frequency limits (per app / per chat) — back off, never hot-loop.
        99991400, 230020 -> ImError.RateLimited(1_000L)

        // The bot is not in the chat / the chat is gone / the tenant has no access.
        230002, 230013, 232009 -> ImError.ChannelUnavailable(chatId, "feishu_$code")

        // Bot capability disabled or the app lacks a required scope: a config error, not a retryable one.
        230006, 230027, 99991672 -> ImError.ChannelUnavailable(chatId, "feishu_$code")

        // Content rejected for length, never silently truncated.
        230025 -> ImError.ContentTooLarge(FeishuApi.MAX_TEXT_LENGTH.toLong(), -1L)

        // Invalid receive id / unsupported chat type: the config points at the wrong id.
        230034, 231203 -> ImError.Protocol("FEISHU_$code", message)

        else -> ImError.Protocol("FEISHU_$code", message)
    }
