package io.sanato.appkit.auth.net.hilt

/**
 * "May this client attach the user's token to a request for [host]?"
 *
 * One function, used by both halves of this module ([AuthInterceptor] to decide whether to attach,
 * [AuthTokenAuthenticator] to decide whether a `401` may cost a forced refresh plus a replay), so
 * the two can never disagree about which hosts are in scope — a split answer here is a token leak
 * on one side or a token that never heals on the other.
 *
 * `null` means "no allow-list configured", i.e. **every** host is in scope. That default is kept
 * because it is the behaviour every existing consumer already has (adding the parameter must not
 * change what a client does today), and it is emphatically **not** a safe default: whoever can get
 * a request onto the client — a redirect, a config value, a URL from a push payload — receives the
 * signed-in user's bearer token. A consumer that knows its API host should pass it.
 *
 * Matching is case-insensitive because `HttpUrl.host` is lower-cased while a hand-written
 * allow-list ("API.Example.com") need not be. It matches the **host only** — not the port, not the
 * scheme — which is the granularity OkHttp itself uses for the cross-host `Authorization` strip.
 */
internal fun Set<String>?.allowsHost(host: String?): Boolean {
    if (this == null) return true
    if (host == null) return false
    return any { it.equals(host, ignoreCase = true) }
}
