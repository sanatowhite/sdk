package io.sanato.appkit.core.i18n

import android.os.Build
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Guards the honest-failure rule of [FrameworkLocaleApplier]: on a device without
 * `android.app.LocaleManager` (below API 33) it reports
 * [LanguageApplierError.UnsupportedApi] instead of silently succeeding, so a debug screen
 * can say the picker is inert here.
 *
 * Runs at the module's own minSdk. A plain JVM test would pass for the wrong reason —
 * `Build.VERSION.SDK_INT` reads 0 there, so the guard trips whether or not it is correct.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [24])
class FrameworkLocaleApplierTest {
    @Test
    fun theTestReallyRunsOnAPre33Device() {
        // Anti-vacuity guard: if the @Config above ever drifts, this fails before the
        // UnsupportedApi assertion below starts passing for the wrong reason.
        assertEquals(24, Build.VERSION.SDK_INT)
    }

    @Test
    fun belowApi33ItReportsUnsupportedApiRatherThanPretendingToWork() =
        runTest {
            val applier = FrameworkLocaleApplier(ApplicationProvider.getApplicationContext())

            val error = applier.apply(tag("de")).requireFailure()
            assertTrue("expected UnsupportedApi, got $error", error is LanguageApplierError.UnsupportedApi)
            assertEquals(
                FrameworkLocaleApplier.MIN_API_LEVEL,
                (error as LanguageApplierError.UnsupportedApi).requiredApiLevel,
            )
            assertEquals(33, error.requiredApiLevel)
        }

    @Test
    fun belowApi33ClearingTheOverrideIsAlsoUnsupported() =
        runTest {
            // "Follow the system" is an apply like any other: on this device it cannot be
            // honoured either, and reporting success would make the picker lie.
            val applier = FrameworkLocaleApplier(ApplicationProvider.getApplicationContext())
            val error = applier.apply(null).requireFailure()
            assertTrue(error is LanguageApplierError.UnsupportedApi)
        }
}
