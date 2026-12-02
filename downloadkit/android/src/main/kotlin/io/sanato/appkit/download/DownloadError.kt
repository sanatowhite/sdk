package io.sanato.appkit.download

/**
 * `:downloadkit`'s equivalent of `:core-net`'s `AppError` / `:core-auth`'s
 * `AuthError` — a domain error type follows its owning capability module, it
 * doesn't get promoted to `:core-common`. Kept a `Throwable` subtype so it can
 * be thrown from [DownloadState.Failed] call sites and logged with a stack trace.
 */
sealed class DownloadError(
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    class Http(
        val code: Int,
    ) : DownloadError("HTTP $code")

    class Network(
        cause: Throwable,
    ) : DownloadError("network error", cause)

    class Io(
        cause: Throwable,
    ) : DownloadError("disk I/O error", cause)

    /**
     * The server's response for a resumed request didn't match what was
     * expected — e.g. a `200` where a `206` was required, or a `Content-Range`
     * whose start offset disagrees with the requested `Range`. Surfacing this
     * as its own error (rather than silently restarting) makes the "server
     * doesn't actually support range requests, or the remote file changed
     * mid-download" case debuggable instead of a silent full re-download.
     */
    class UnexpectedResponse(
        val httpCode: Int,
        detail: String,
    ) : DownloadError("unexpected response for resume: HTTP $httpCode ($detail)")

    class ChecksumMismatch(
        val expected: String,
        val actual: String,
    ) : DownloadError("sha256 mismatch: expected=$expected actual=$actual")

    class Canceled : DownloadError("canceled by caller")

    /**
     * A task needed request credentials that were deliberately not written to
     * disk (see `store/TaskStore.kt`), so this process cannot legitimately
     * continue it. Not retryable by design: retrying would produce an endless
     * stream of `401`s against a server that is behaving correctly.
     *
     * Recovery is [Downloader.enqueue] with the request (and its headers) again,
     * which replaces the failed task rather than resuming it.
     */
    class CredentialsUnavailable :
        DownloadError(
            "request credentials were not persisted (the download directory is on external storage); " +
                "re-enqueue the request with its headers to continue",
        )

    class MaxRetriesExceeded(
        val attempts: Int,
        cause: Throwable?,
    ) : DownloadError("gave up after $attempts attempts", cause)

    class Unknown(
        cause: Throwable,
    ) : DownloadError(cause.message ?: "unknown error", cause)
}
