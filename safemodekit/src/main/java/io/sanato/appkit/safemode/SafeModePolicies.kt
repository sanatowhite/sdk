package io.sanato.appkit.safemode

/**
 * The two decisions this module makes that are *not* about drawing a decoy page, pulled
 * out as pure functions so they can be tested on the JVM — `:safemodekit` has no
 * Robolectric and deliberately keeps zero test-time Android coupling.
 *
 * Both are security decisions, not conveniences: [EnablePolicy] decides whether a lock is
 * allowed to exist at all, [DecoyUrl] decides what the lock is allowed to render.
 */
internal object EnablePolicy {
    /**
     * Enabling a lock requires that the device can actually authenticate. Otherwise the only
     * way back into the app is the hold gesture on the decoy page, which anyone holding the
     * phone can perform — a "lock" with no key.
     *
     * Disabling is always allowed: refusing that could strand a user inside the decoy after
     * they removed their screen lock.
     */
    fun allows(
        enabled: Boolean,
        canAuthenticate: Boolean,
    ): Boolean = !enabled || canAuthenticate
}

internal object DecoyUrl {
    /**
     * The decoy page is loaded into a WebView that the *user* believes is another app's
     * browser, so it must be a real remote page. `file://`, `content://` and `javascript:`
     * would let whoever configures the app render local files or script inside that page,
     * and a scheme-only check is cheap enough that there is no reason to rely on the KDoc
     * that already said "http(s) only" and on nothing else.
     *
     * Accepts only `http`/`https` with a non-empty host. Everything else — including a
     * malformed URL — is rejected, and the caller falls back to leaving the decoy blank
     * rather than showing something the configuration did not intend.
     */
    fun isAllowed(url: String): Boolean {
        val trimmed = url.trim()
        // Require an explicit "://": `https:example.com` is a *relative* reference, not an
        // absolute URL, and WebView would resolve it against whatever it last loaded.
        val separator = trimmed.indexOf("://")
        if (separator <= 0) return false
        val scheme = trimmed.substring(0, separator).lowercase()
        if (scheme != "http" && scheme != "https") return false
        val authority =
            trimmed
                .substring(separator + 3)
                .substringBefore('/')
                .substringBefore('?')
                .substringBefore('#')
        return authority.isNotBlank()
    }
}
