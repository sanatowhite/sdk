package io.sanato.appkit.core.data

import android.content.Context
import androidx.datastore.preferences.core.emptyPreferences
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File

/**
 * A corrupt `user_settings.preferences_pb` (interrupted write, bad flash, an OS upgrade that
 * changed the format) used to be terminal: `DataStore.data` rethrows `CorruptionException` on
 * *every* collection, so any host that collects `UserSettingsRepository.settings` without its own
 * try/catch crashes on every launch and has no self-healing path — the only escape is clearing app
 * data. `:feature-settings`'s `AppEntryViewModel` happened to swallow it; the repository layer did
 * not.
 *
 * This is the end-to-end half of the fix and the *only* test touching
 * `Context.userSettingsDataStore`, because that delegate caches one process-wide instance: a second
 * test method would be talking to an instance whose files directory Robolectric already replaced.
 * Everything else lives in `UserSettingsCorruptionHandlerTest`.
 */
@RunWith(RobolectricTestRunner::class)
class UserSettingsDataStoreCorruptionTest {
    @Test
    fun `a corrupt preferences file is replaced instead of failing every read`() {
        val context: Context = ApplicationProvider.getApplicationContext()
        val preferencesFile = File(context.filesDir, "datastore/user_settings.preferences_pb")
        preferencesFile.parentFile?.mkdirs()
        // Whatever DataStore's proto serializer cannot parse — the shape of an interrupted write.
        preferencesFile.writeBytes(ByteArray(64) { 0xFF.toByte() })

        var reported: Throwable? = null
        UserSettingsDataStoreCorruption.onReset = { reported = it }
        try {
            val preferences = runBlocking { context.userSettingsDataStore.data.first() }

            assertEquals(
                "a corrupt file must degrade to defaults, not to a crash loop",
                emptyPreferences(),
                preferences,
            )
            assertNotNull("the reset must be reported, not swallowed", reported)
        } finally {
            UserSettingsDataStoreCorruption.onReset = null
        }
    }
}
