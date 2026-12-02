package io.sanato.apptemplate.di

import android.app.Application
import io.mockk.mockk
import io.sanato.appkit.core.telemetry.AnrReport
import io.sanato.appkit.core.telemetry.FrameReport
import io.sanato.appkit.core.telemetry.NetworkRequestReport
import io.sanato.appkit.core.telemetry.StartupReport
import io.sanato.appkit.core.telemetry.Telemetry
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The persisted `UserSettings.telemetryEnabled` has to reach the telemetry graph, not just the
 * switch in the settings screen — that disconnect is the whole defect. `:app` owns this wiring on
 * purpose: `:core-telemetry` knows how to be switched off, `:core-data` knows the preference, and
 * only the host knows both.
 *
 * Every flow here completes on purpose (`flowOf` / a finite `flow {}`) instead of a
 * `MutableStateFlow`: production runs a subscription for the life of the process, and `runTest`
 * would sit on that child job forever.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class TelemetryConsentInitializerTest {
    private class RecordingTelemetry : Telemetry {
        override val isEnabled: Boolean = true
        val collectionStates = mutableListOf<Boolean>()

        override fun setCollectionEnabled(enabled: Boolean) {
            collectionStates += enabled
        }

        override fun event(
            name: String,
            params: Map<String, Any?>,
        ) = Unit

        override fun screenView(screenName: String) = Unit

        override fun startup(report: StartupReport) = Unit

        override fun frame(report: FrameReport) = Unit

        override fun networkRequest(report: NetworkRequestReport) = Unit

        override fun crash(
            throwable: Throwable,
            fatal: Boolean,
        ) = Unit

        override fun anr(report: AnrReport) = Unit
    }

    private fun TestScope.runWith(
        telemetry: Telemetry,
        consent: Flow<Boolean>,
    ) {
        TelemetryConsentInitializer(
            telemetry = telemetry,
            telemetryEnabled = consent,
            scope = this,
        ).init(mockk<Application>(relaxed = true))
        advanceUntilIdle()
    }

    @Test
    fun `the persisted preference is applied at startup`() =
        runTest {
            val telemetry = RecordingTelemetry()

            runWith(telemetry, flowOf(true))

            assertEquals(listOf(true), telemetry.collectionStates)
        }

    @Test
    fun `turning the switch off later is applied too`() =
        runTest {
            val telemetry = RecordingTelemetry()

            runWith(
                telemetry,
                flow {
                    emit(true)
                    emit(false)
                },
            )

            assertEquals(listOf(true, false), telemetry.collectionStates)
        }

    @Test
    fun `re-emitting the same preference does not re-apply it`() =
        runTest {
            val telemetry = RecordingTelemetry()

            runWith(telemetry, flowOf(false, false, false))

            assertEquals(listOf(false), telemetry.collectionStates)
        }

    @Test
    fun `a failing settings read leaves the backend at its safe default instead of crashing`() =
        runTest {
            val telemetry = RecordingTelemetry()

            runWith(telemetry, flow { throw IllegalStateException("disk on fire") })

            // Nothing was applied, so `FirebaseTelemetry` stays at its opt-in default (off) —
            // the failure direction is "collect nothing", never "collect everything".
            assertEquals(emptyList<Boolean>(), telemetry.collectionStates)
        }
}
