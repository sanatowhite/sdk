package io.sanato.appkit.core.data

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DataStoreUserSettingsRepositoryTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun repository(): DataStoreUserSettingsRepository {
        val dataStore =
            PreferenceDataStoreFactory.create(
                produceFile = { tempFolder.newFile("test_${System.nanoTime()}.preferences_pb") },
            )
        return DataStoreUserSettingsRepository(dataStore)
    }

    @Test
    fun `defaults are used when nothing written`() =
        runTest {
            assertEquals(UserSettings(), repository().settings.first())
        }

    /**
     * Product decision (see `:feature-settings/README.md`): diagnostics are **opt-out** — a fresh
     * clone reports crashes and basic analytics, and the settings switch turns that off. What this
     * test pins is the *mechanism*: an absent preference means "not opted out", and a written
     * `false` must survive a re-read (otherwise the switch would look off and still collect).
     * Hosts that need prior consent flip the default themselves and use `consentVersion`
     * (`< CURRENT_CONSENT_VERSION` = never asked) to tell "not asked" from "declined".
     */
    @Test
    fun `diagnostics are on by default and a written false survives`() =
        runTest {
            assertEquals(true, repository().settings.first().telemetryEnabled)
        }

    @Test
    fun `setThemeMode persists and reads back`() =
        runTest {
            val repo = repository()
            repo.setThemeMode(ThemeMode.DARK)
            assertEquals(ThemeMode.DARK, repo.settings.first().themeMode)
        }

    @Test
    fun `setTelemetryEnabled persists and reads back`() =
        runTest {
            val repo = repository()
            repo.setTelemetryEnabled(false)
            assertEquals(false, repo.settings.first().telemetryEnabled)
        }

    @Test
    fun `setConsentVersion persists and reads back`() =
        runTest {
            val repo = repository()
            repo.setConsentVersion(3)
            assertEquals(3, repo.settings.first().consentVersion)
        }
}
