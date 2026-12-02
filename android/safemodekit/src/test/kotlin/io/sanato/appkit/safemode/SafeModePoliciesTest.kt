package io.sanato.appkit.safemode

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Truth tables for the two security decisions `:safemodekit` makes outside of drawing the
 * decoy page. Both are pure so they can be pinned here — the module has no Robolectric on
 * purpose, which means anything that needs a real `Context` is a documented coverage gap
 * rather than a test.
 */
class SafeModePoliciesTest {
    // ── EnablePolicy ────────────────────────────────────────────────────

    @Test
    fun enablingRequiresThatTheDeviceCanAuthenticate() {
        assertTrue(EnablePolicy.allows(enabled = true, canAuthenticate = true))
        assertFalse(
            "a device with no lock screen / biometrics must not be able to turn the lock on — " +
                "the hold gesture would be the only key",
            EnablePolicy.allows(enabled = true, canAuthenticate = false),
        )
    }

    @Test
    fun disablingIsAlwaysAllowed() {
        // Otherwise a user who removes their screen lock is trapped inside the decoy page.
        assertTrue(EnablePolicy.allows(enabled = false, canAuthenticate = true))
        assertTrue(EnablePolicy.allows(enabled = false, canAuthenticate = false))
    }

    // ── DecoyUrl ────────────────────────────────────────────────────────

    @Test
    fun onlyHttpAndHttpsDecoyUrlsAreAllowed() {
        assertTrue(DecoyUrl.isAllowed("https://example.com"))
        assertTrue(DecoyUrl.isAllowed("http://example.com/path?q=1"))
        assertTrue(DecoyUrl.isAllowed("  https://example.com  "))
    }

    @Test
    fun nonWebSchemesAreRejected() {
        // These are the ones that turn "a page pretending to be a browser" into "a page that
        // can read the app's private files or run whatever it likes in that context".
        listOf(
            "file:///data/data/io.sanato.apptemplate/files/secret",
            "content://com.android.providers.contacts/contacts",
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "intent://evil#Intent;end",
        ).forEach { url ->
            assertFalse("$url must be rejected", DecoyUrl.isAllowed(url))
        }
    }

    @Test
    fun structurallyBrokenUrlsAreRejected() {
        listOf("", "   ", "https://", "https:///path", "example.com", "https:example.com").forEach { url ->
            assertFalse("'$url' must be rejected", DecoyUrl.isAllowed(url))
        }
    }
}
