package io.sanato.updatechecker

import android.net.Uri

/**
 * Both URLs in the update flow are required to be `https`.
 *
 * This is not belt-and-braces: everything this SDK can check about the *payload* is delivered by
 * the same two documents. `sha256`, `apkUrl` and `versionCode` all arrive over `configUrl`, and
 * the bytes arrive over `apkUrl` — a plain-http either can be rewritten in transit by anyone on
 * the path (a captive portal, a hostile Wi-Fi, a proxy), and the rewritten document carries a
 * `sha256` that matches the rewritten APK. What still stops that attack is [ApkVerifier]'s
 * signature comparison; `https` is what stops it from being worth trying.
 *
 * Leaving the scheme to `HttpURLConnection`/`DownloadManager` redirect defaults would mean the
 * downgrade protection depends on the redirect policy of whichever client version happens to be
 * on the device. It is decided here instead, and a rejected URL is a normal `UpdateResult.Error`,
 * never a thrown exception.
 *
 * Behaviour change: a host debugging against a local `http://` server has to serve over TLS (or
 * use a self-signed cert it trusts) now. Documented in README's "我们校验什么/不校验什么".
 */
internal object UpdateUrlPolicy {
    private const val SCHEME = "https"

    fun isHttps(url: String): Boolean {
        val uri = Uri.parse(url.trim())
        return SCHEME.equals(uri.scheme, ignoreCase = true) && !uri.host.isNullOrEmpty()
    }

    fun rejection(
        field: String,
        url: String,
    ): String =
        "$field must be an https url, refusing \"$url\": " +
            "an update source that can be rewritten in transit can also rewrite the sha256/versionCode it ships"
}
