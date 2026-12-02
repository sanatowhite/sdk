package io.sanato.appkit.core.data

import androidx.datastore.core.CorruptionException
import androidx.datastore.preferences.core.emptyPreferences
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.shadows.ShadowLog

/**
 * The corrupt-file *mechanics* need a real `Context` (see `UserSettingsDataStoreCorruptionTest`);
 * "what a reset turns into" and "does anyone hear about it" do not. Keeping them here means the
 * reporting contract can be pinned without depending on the process-wide DataStore instance the
 * `Context.userSettingsDataStore` delegate caches.
 */
@RunWith(RobolectricTestRunner::class)
class UserSettingsCorruptionHandlerTest {
    @After
    fun tearDown() {
        UserSettingsDataStoreCorruption.onReset = null
    }

    private fun corruption() = CorruptionException("corrupt preferences", RuntimeException("bad bytes"))

    @Test
    fun `corruption is replaced by the empty preference set`() {
        val reset = runBlocking { userSettingsCorruptionHandler().handleCorruption(corruption()) }

        assertEquals(emptyPreferences(), reset)
    }

    @Test
    fun `corruption is reported through the host hook`() {
        var reported: Throwable? = null
        UserSettingsDataStoreCorruption.onReset = { reported = it }

        val cause = corruption()
        runBlocking { userSettingsCorruptionHandler().handleCorruption(cause) }

        assertSame("the hook must receive the original cause", cause, reported)
    }

    @Test
    fun `corruption is reported to Logcat even without a host hook`() {
        UserSettingsDataStoreCorruption.onReset = null
        ShadowLog.clear()

        runBlocking { userSettingsCorruptionHandler().handleCorruption(corruption()) }

        assertNotNull(
            "a reset must never be silent — a host that did not install the hook still needs " +
                "a trace: ${ShadowLog.getLogs().joinToString("\n") { "${it.tag}: ${it.msg}" }}",
            ShadowLog.getLogs().firstOrNull { it.tag == "UserSettingsDataStore" },
        )
    }

    @Test
    fun `a throwing hook cannot break recovery`() {
        UserSettingsDataStoreCorruption.onReset = { throw IllegalStateException("hook boom") }

        val reset = runBlocking { userSettingsCorruptionHandler().handleCorruption(corruption()) }

        assertEquals("recovery wins over a broken diagnostics hook", emptyPreferences(), reset)
    }

    @Test
    fun `no hook installed is not an error`() {
        UserSettingsDataStoreCorruption.onReset = null

        val reset = runBlocking { userSettingsCorruptionHandler().handleCorruption(corruption()) }

        assertNotNull(reset)
        assertNull(UserSettingsDataStoreCorruption.onReset)
    }
}
