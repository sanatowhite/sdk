package io.sanato.appkit.im.transport.slack

import io.sanato.appkit.core.common.AppResult

/**
 * Carrier credentials for the personal Slack pipeline.
 *
 * **Red line** (docs/im-sdk-architecture.md §7.3.1): [BotToken] means the
 * `xoxb-` is inside the APK and can be extracted. That is acceptable **only**
 * for a single person's private workspace, and must never ship to end users —
 * use `:im-transport-firebase` or a relay for anything public. A release build
 * must fail when a non-empty token is baked in (`verifyRecipientKeyRotation`'s
 * sibling gate, `tools/bootstrap.sh`'s fork checklist).
 *
 * `toString()` is redacted everywhere: a token in a log line is a full workspace
 * takeover.
 */
public sealed interface SlackCredentials {
    public class BotToken(
        public val accessToken: String,
        public val teamId: String,
        public val botUserId: String,
        public val scopes: Set<String> = emptySet(),
    ) : SlackCredentials {
        override fun toString(): String = "BotToken(team=$teamId, bot=$botUserId, token=${redact(accessToken)})"
    }

    public class UserToken(
        public val accessToken: String,
        public val refreshToken: String?,
        public val teamId: String,
        public val userId: String,
        public val scopes: Set<String> = emptySet(),
        public val expiresAtMillis: Long? = null,
    ) : SlackCredentials {
        override fun toString(): String = "UserToken(team=$teamId, user=$userId, token=${redact(accessToken)})"
    }

    /** Write-only fallback: no history, so no downlink. Prototype only. */
    public class IncomingWebhook(
        public val url: String,
        public val channelId: String,
    ) : SlackCredentials {
        override fun toString(): String = "IncomingWebhook(channel=$channelId, url=${redact(url)})"
    }

    /** The `token` for `Authorization: Bearer`; `null` for a webhook (no bearer auth). */
    public val bearerToken: String?
        get() =
            when (this) {
                is BotToken -> accessToken
                is UserToken -> accessToken
                is IncomingWebhook -> null
            }

    public companion object {
        /** Keep the first 4 characters at most — enough to tell two tokens apart, useless to an attacker. */
        internal fun redact(secret: String): String =
            when {
                secret.isEmpty() -> ""
                secret.length <= 4 -> "****"
                else -> secret.take(4) + "…"
            }
    }
}

/**
 * Supplies (and refreshes) credentials. The transport never reads a token from
 * `BuildConfig`/`SharedPreferences` itself — rotation, personal-vs-OAuth mode
 * and revocation all live behind this seam (§7.3.1).
 */
public fun interface SlackCredentialProvider {
    public suspend fun credentials(): AppResult<SlackCredentials>
}

/** Static provider for the personal/internal build. Do not use for distributed apps. */
public class StaticSlackCredentialProvider(
    private val credentials: SlackCredentials,
) : SlackCredentialProvider {
    override suspend fun credentials(): AppResult<SlackCredentials> = AppResult.Success(credentials)
}
