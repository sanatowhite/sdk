package io.sanato.appkit.feature.settings

import io.mockk.every
import io.mockk.mockk
import io.sanato.appkit.core.data.FakeUserSettingsRepository
import io.sanato.appkit.core.data.UserSettings
import io.sanato.appkit.core.data.UserSettingsRepository
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import java.io.IOException

@OptIn(ExperimentalCoroutinesApi::class)
class AppEntryViewModelTest {
    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    /**
     * Regression: a throwing `settings` read (DataStore's `ReadException` /
     * `CorruptionException`, both `IOException`) used to escape the flow, fail
     * `stateIn`'s sharing coroutine and crash the process through
     * `Thread.uncaughtExceptionHandler`. Without the fix the state never leaves
     * `null` (production: a crash), so asserting `true` is the guard.
     */
    @Test
    fun `a throwing settings read requires consent instead of crashing`() =
        runTest {
            val repository = mockk<UserSettingsRepository>()
            every { repository.settings } returns
                flow { throw IOException("corrupt user_settings.preferences_pb") }

            val viewModel = AppEntryViewModel(repository)
            testDispatcher.scheduler.advanceUntilIdle()

            assertEquals(true, viewModel.consentRequired.value)
        }

    @Test
    fun `a healthy read of an already-accepted consent version does not require consent`() =
        runTest {
            val repository = FakeUserSettingsRepository(UserSettings(consentVersion = CURRENT_CONSENT_VERSION))

            val viewModel = AppEntryViewModel(repository)
            testDispatcher.scheduler.advanceUntilIdle()

            assertEquals(false, viewModel.consentRequired.value)
        }
}
