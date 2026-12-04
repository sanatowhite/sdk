package io.sanato.appkit.im.hilt

import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.net.AppError

/**
 * One-way bridge from the IM error hierarchy to `:core-net`'s `AppError`.
 *
 * It lives in the assembly module, **not** in `:core-im`: `AppError` belongs to
 * `:core-net`, and `:core-im` is Tier 1 with no glue outside `:core-common` +
 * `:core-im-crypto`. Putting the mapping here keeps both rules intact and still
 * gives hosts a single call at the boundary where they already speak `AppError`.
 *
 * Never the reverse direction: adding an `ImError` subclass to `AppError` would
 * break every consumer's exhaustive `when` (ADR 0012).
 */
public fun ImError.toAppError(): AppError =
    when (this) {
        is ImError.NotAuthenticated -> AppError.Http(401, "UNAUTHENTICATED")
        is ImError.DeviceRevoked -> AppError.Http(401, "DEVICE_REVOKED")
        is ImError.SessionExpired -> AppError.Http(401, "SESSION_EXPIRED")
        is ImError.RateLimited -> AppError.Http(429, "RATE_LIMITED")
        is ImError.ChannelUnavailable -> AppError.Http(503, "CHANNEL_UNAVAILABLE")
        is ImError.UnsupportedContent -> AppError.Http(422, "UNSUPPORTED_CONTENT")
        is ImError.ContentTooLarge -> AppError.Http(413, "CONTENT_TOO_LARGE")
        is ImError.Conflict -> AppError.Http(409, "CONFLICT")
        is ImError.NotFound -> AppError.Http(404, "NOT_FOUND")
        is ImError.Protocol -> AppError.Http(400, code)
        is ImError.Crypto -> AppError.Serialization(this)
        is ImError.Network -> AppError.NoConnectivity(this)
        is ImError.Unknown -> AppError.Unknown(this)
    }
