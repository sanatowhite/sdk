package io.sanato.appkit.im.transport.feishu

import io.sanato.appkit.core.common.AppResult

/**
 * Carrier credentials for the personal Feishu (Lark) pipeline.
 *
 * **Red line** (docs/im-sdk-architecture.md §7.5): [TenantApp] means the
 * `app_secret` is inside the APK and can be extracted, exactly like Slack's
 * `xoxb-`. That is acceptable **only** for a single person's private tenant /
 * a self-built internal app, and must never ship to end users — use
 * `:im-transport-firebase` or a relay for anything public. A release build must
 * fail when a non-empty secret is baked in (`tools/bootstrap.sh`'s fork
 * checklist).
 *
 * [AccessToken] exists for hosts that mint `tenant_access_token` out of band
 * (2 h TTL, no refresh token): the transport then has no secret to leak but must
 * fail closed with [io.sanato.appkit.core.im.ImError.NotAuthenticated] once the
 * token's `expiresAtMillis` has passed.
 *
 * `toString()` is redacted everywhere: a secret in a log line is a tenant-wide
 * takeover.
 */
public sealed interface FeishuCredentials {
    /** Self-built app (`app_id`/`app_secret`) — the 2 h `tenant_access_token` is refreshed here. */
    public class TenantApp(
        public val appId: String,
        public val appSecret: String,
        public val tenantKey: String? = null,
    ) : FeishuCredentials {
        override fun toString(): String =
            "TenantApp(app=$appId, tenant=${tenantKey ?: ""}, secret=${redact(appSecret)})"
    }

    /**
     * Host-supplied `tenant_access_token`. The transport never persists it and
     * never tries to refresh it — [expiresAtMillis] is checked before each call.
     */
    public class AccessToken(
        public val accessToken: String,
        public val expiresAtMillis: Long,
        public val tenantKey: String? = null,
    ) : FeishuCredentials {
        override fun toString(): String = "AccessToken(tenant=${tenantKey ?: ""}, token=${redact(accessToken)})"
    }

    public companion object {
        /** Keep the first 4 characters at most — enough to tell two secrets apart, useless to an attacker. */
        internal fun redact(secret: String): String =
            when {
                secret.isEmpty() -> ""
                secret.length <= 4 -> "****"
                else -> secret.take(4) + "…"
            }
    }
}

/**
 * Supplies (and refreshes) credentials. The transport never reads a secret from
 * `BuildConfig`/`SharedPreferences` itself — rotation, personal-vs-tenant mode
 * and revocation all live behind this seam (docs/im-sdk-architecture.md §7.5).
 */
public fun interface FeishuCredentialProvider {
    public suspend fun credentials(): AppResult<FeishuCredentials>
}

/** Static provider for the personal/internal build. Do not use for distributed apps. */
public class StaticFeishuCredentialProvider(
    private val credentials: FeishuCredentials,
) : FeishuCredentialProvider {
    override suspend fun credentials(): AppResult<FeishuCredentials> = AppResult.Success(credentials)
}
