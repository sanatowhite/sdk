package io.sanato.appkit.im.transport.slack

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImError

/**
 * The slice of the Slack Web API this transport needs.
 *
 * Deliberately an interface taking plain types: no OkHttp/Retrofit type may leak
 * into the module's public API (ADR 0009 / ADR 0011), and tests can substitute a
 * fake without a socket.
 *
 * v1 uses `chat.postMessage` + `conversations.history` only. `chat.update`,
 * `chat.delete`, `users.lookupByEmail`, `conversations.open`, file upload and
 * reactions belong to the server-side channel adapter (§7.3.2) and stay out of
 * the client pipeline until Phase 3 — adding them here with no caller would be
 * untested dead code.
 */
public interface SlackApi {
    /**
     * `chat.postMessage`.
     *
     * @param metadataEventType Slack Message Metadata `event_type` — the server
     *   uses `im_sdk_msg` to find our envelopes and `cmid` in the payload for
     *   idempotency. Slack's Web API **silently ignores `client_msg_id`**, so this
     *   is the only idempotency hook (§7.3.1).
     * @return the Slack `ts`, a string identity — never parse it as a `Double`.
     */
    public suspend fun postMessage(
        channelId: String,
        text: String,
        metadataEventType: String,
        metadata: Map<String, String>,
        threadTs: String? = null,
    ): AppResult<String>

    /** One page of `conversations.history`, newest-first Slack ordering. */
    public suspend fun history(
        channelId: String,
        oldestExclusive: String?,
        limit: Int = 100,
    ): AppResult<List<SlackMessage>>

    /** `auth.test` — identifies the workspace this token belongs to. */
    public suspend fun authTest(): AppResult<SlackAuth>

    public companion object {
        /** Slack's hard approval gate is `msg_too_long` at ~4,000; we stay under 3,500. */
        public const val MAX_TEXT_LENGTH: Int = 3500
    }
}

/** Minimal Slack message shape. `ts` stays a `String` on purpose (§7.3.2 坑 4). */
public class SlackMessage private constructor(
    public val ts: String,
    public val text: String?,
    public val subtype: String?,
    public val botId: String?,
    public val metadata: Map<String, String>,
    public val hasFiles: Boolean,
) {
    public class Builder(
        private val ts: String,
    ) {
        private var text: String? = null
        private var subtype: String? = null
        private var botId: String? = null
        private var metadata: Map<String, String> = emptyMap()
        private var hasFiles: Boolean = false

        public fun setText(value: String?): Builder = apply { text = value }

        public fun setSubtype(value: String?): Builder = apply { subtype = value }

        public fun setBotId(value: String?): Builder = apply { botId = value }

        public fun setMetadata(value: Map<String, String>): Builder = apply { metadata = value }

        public fun setHasFiles(value: Boolean): Builder = apply { hasFiles = value }

        public fun build(): SlackMessage = SlackMessage(ts, text, subtype, botId, metadata, hasFiles)
    }

    override fun toString(): String = "SlackMessage(ts=$ts, subtype=$subtype, bot=$botId)"
}

/** `auth.test` result. */
public class SlackAuth private constructor(
    public val teamId: String,
    public val teamName: String?,
    public val userId: String,
    public val botId: String?,
) {
    public class Builder(
        private val teamId: String,
        private val userId: String,
    ) {
        private var teamName: String? = null
        private var botId: String? = null

        public fun setTeamName(value: String?): Builder = apply { teamName = value }

        public fun setBotId(value: String?): Builder = apply { botId = value }

        public fun build(): SlackAuth = SlackAuth(teamId, teamName, userId, botId)
    }
}

/** Maps a Slack Web API error string to the IM error hierarchy (§7.3.1 error table). */
internal fun slackError(
    code: String,
    channelId: String,
): ImError =
    when (code) {
        "channel_not_found", "not_in_channel", "is_archived" -> ImError.ChannelUnavailable(channelId, code)
        "invalid_auth", "token_revoked", "not_authed", "account_inactive" -> ImError.NotAuthenticated()
        "ratelimited", "rate_limited" -> ImError.RateLimited(1_000L)
        "msg_too_long" -> ImError.ContentTooLarge(SlackApi.MAX_TEXT_LENGTH.toLong(), -1L)
        "invalid_arguments", "missing_scope" -> ImError.Protocol(code, "check bot scopes")
        else -> ImError.Protocol(code)
    }
