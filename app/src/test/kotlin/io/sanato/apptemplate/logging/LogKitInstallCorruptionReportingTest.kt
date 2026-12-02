package io.sanato.apptemplate.logging

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import io.sanato.appkit.core.data.UserSettingsDataStoreCorruption
import org.junit.After
import org.junit.Assert.assertNotNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * `:core-data` resets a corrupt `user_settings` file and reports the reset through
 * `UserSettingsDataStoreCorruption.onReset`. Nobody installs that hook by default, so a host that
 * does not wire it only ever gets a Logcat line — which is nothing at all on a release device.
 *
 * `:app` is the template, so it has to show the wiring *and* where it goes: inside
 * `LogKitInstall.install()`, i.e. from `attachBaseContext`, before Hilt exists. That placement is
 * load-bearing — the DataStore file is first read by an `@Eager` initializer and Dagger's `Set` has
 * no ordering guarantee — so the test drives the real entry point rather than a helper next to it.
 */
@RunWith(RobolectricTestRunner::class)
class LogKitInstallCorruptionReportingTest {
    @After
    fun tearDown() {
        UserSettingsDataStoreCorruption.onReset = null
    }

    @Test
    fun `installing logkit installs the corruption reporter`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        UserSettingsDataStoreCorruption.onReset = null

        LogKitInstall.install(context as android.app.Application)

        assertNotNull(
            "a corrupt settings file must reach diagnostics, not just Logcat",
            UserSettingsDataStoreCorruption.onReset,
        )
    }

    @Test
    fun `a reported reset never throws`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        LogKitInstall.install(context as android.app.Application)

        // LogKit is installed here, but the reporter must still swallow anything that goes wrong
        // while logging: throwing would turn a recoverable corrupt file back into a crash.
        UserSettingsDataStoreCorruption.onReset?.invoke(IllegalStateException("CorruptionException"))
    }
}
