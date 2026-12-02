package io.sanato.updatechecker

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * `isHttps` is the one place the update flow decides whether a URL is trusted enough to fetch,
 * so the exception below has to be exactly as narrow as it claims: plain http is allowed **only**
 * for loopback, where there is no path to attack.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdateUrlPolicyTest {
    @Test
    fun httpsIsAccepted() {
        assertTrue(UpdateUrlPolicy.isHttps("https://example.com/update.json"))
        assertTrue(UpdateUrlPolicy.isHttps("  HTTPS://example.com/x  "))
    }

    @Test
    fun plainHttpOnLoopbackIsAcceptedForLocalRuns() {
        // The capability matrix serves the APK from an in-process server; without this the
        // real download → verify → install path cannot be exercised at all.
        assertTrue(UpdateUrlPolicy.isHttps("http://127.0.0.1:8080/update.json"))
        assertTrue(UpdateUrlPolicy.isHttps("http://localhost:8080/app.apk"))
        assertTrue(UpdateUrlPolicy.isHttps("http://[::1]:8080/app.apk"))
    }

    @Test
    fun plainHttpAnywhereElseIsRefused() {
        listOf(
            "http://example.com/update.json",
            "http://192.168.1.10/update.json",
            "http://10.0.2.2:8080/update.json",
            // The loopback exemption is on the host, not on a substring that happens to contain it.
            "http://127.0.0.1.evil.example/update.json",
            "http://evil.example/?next=http://127.0.0.1/",
        ).forEach { url ->
            assertFalse("$url must be refused", UpdateUrlPolicy.isHttps(url))
        }
    }

    @Test
    fun otherSchemesAreRefused() {
        listOf(
            "file:///sdcard/update.json",
            "content://x/y",
            "ftp://example.com/a",
            "/relative/path",
            "",
        ).forEach { url ->
            assertFalse("'$url' must be refused", UpdateUrlPolicy.isHttps(url))
        }
    }
}
