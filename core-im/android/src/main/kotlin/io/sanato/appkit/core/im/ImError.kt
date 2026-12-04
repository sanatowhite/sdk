package io.sanato.appkit.core.im

/**
 * Every IM failure, as a standalone hierarchy.
 *
 * Deliberately **not** new `AppError` subclasses: adding a subclass to a sealed
 * type that consumers `when` over is a source-breaking change `apiCheck` cannot
 * see (ADR 0012). [toAppError] is the one-way bridge for hosts that already
 * speak `:core-net`'s error type.
 *
 * [Crypto] deliberately carries no cause message in `toString()`: key ids and
 * buffer lengths are diagnostic gold for an attacker and must not reach
 * telemetry (docs/im-sdk-architecture.md §10.2).
 */
public sealed class ImError(
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    /** No usable device token/session: re-authenticate before retrying. */
    public class NotAuthenticated(
        cause: Throwable? = null,
    ) : ImError("not authenticated", cause)

    /** Server revoked this device; stop reconnecting and wipe local state. */
    public class DeviceRevoked(
        public val deviceId: String,
    ) : ImError("device revoked: $deviceId")

    /** The DSK handshake expired or was lost — one re-handshake is allowed. */
    public class SessionExpired(
        public val sessionId: String?,
    ) : ImError("session expired: $sessionId")

    public class Network(
        cause: Throwable? = null,
    ) : ImError("network error", cause)

    public class RateLimited(
        public val retryAfterMillis: Long,
    ) : ImError("rate limited; retry after ${retryAfterMillis}ms")

    public class ChannelUnavailable(
        public val channelId: String,
        public val reason: String,
    ) : ImError("channel $channelId unavailable: $reason")

    public class UnsupportedContent(
        public val channelId: String,
        public val contentType: String,
    ) : ImError("channel $channelId does not support $contentType")

    public class ContentTooLarge(
        public val maxBytes: Long,
        public val actualBytes: Long,
    ) : ImError("content too large: $actualBytes > $maxBytes")

    /** Idempotency conflict: a *different* payload already used this `clientMessageId`. */
    public class Conflict(
        public val serverMessageId: String,
    ) : ImError("conflict with existing message $serverMessageId")

    public class NotFound(
        public val what: String,
    ) : ImError("not found: $what")

    /** Wire/protocol violation (bad JSON, bad AAD field, unexpected frame). */
    public class Protocol(
        public val code: String,
        public val detail: String? = null,
    ) : ImError("protocol error: $code")

    /** Decryption/verification failure. Never retried against the same DSK. */
    public class Crypto(
        public val reason: String,
        cause: Throwable? = null,
    ) : ImError("crypto error: $reason", cause) {
        override fun toString(): String = "ImError.Crypto($reason)"
    }

    public class Unknown(
        cause: Throwable? = null,
    ) : ImError(cause?.message ?: "unknown error", cause)

    /** Stable, log-safe identifier. Never includes ids or payload bytes. */
    public val codeName: String
        get() =
            when (this) {
                is NotAuthenticated -> "UNAUTHENTICATED"
                is DeviceRevoked -> "DEVICE_REVOKED"
                is SessionExpired -> "SESSION_EXPIRED"
                is Network -> "NETWORK"
                is RateLimited -> "RATE_LIMITED"
                is ChannelUnavailable -> "CHANNEL_UNAVAILABLE"
                is UnsupportedContent -> "UNSUPPORTED_CONTENT"
                is ContentTooLarge -> "CONTENT_TOO_LARGE"
                is Conflict -> "CONFLICT"
                is NotFound -> "NOT_FOUND"
                is Protocol -> code
                is Crypto -> "CRYPTO_INVALID"
                is Unknown -> "SERVER_ERROR"
            }

    /** `true` for failures the outbox may retry with the same `clientMessageId`. */
    public val retryable: Boolean
        get() =
            when (this) {
                is Network, is RateLimited, is Unknown -> true
                else -> false
            }
}

/**
 * Normalises `AppResult.Failure.error` (typed `Throwable` by `:core-common`) back
 * to [ImError]. The engine only ever constructs `ImError`s, so this is a cast in
 * practice; the fallback keeps a host-supplied transport that throws something
 * else from crashing the receive loop.
 */
public fun Throwable.asImError(): ImError = this as? ImError ?: ImError.Unknown(this)
