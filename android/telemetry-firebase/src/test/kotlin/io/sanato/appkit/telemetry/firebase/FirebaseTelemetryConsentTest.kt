package io.sanato.appkit.telemetry.firebase

import com.google.firebase.analytics.FirebaseAnalytics
import com.google.firebase.crashlytics.FirebaseCrashlytics
import io.mockk.clearMocks
import io.mockk.mockk
import io.mockk.verify
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The defect this pins: `FirebaseTelemetry.isEnabled` was a hardcoded `true`, and
 * `setAnalyticsCollectionEnabled`/`setCrashlyticsCollectionEnabled` appear **nowhere** in the
 * repository. A user who turned "Share diagnostics" off kept getting their events recorded and
 * their crashes uploaded — the screen lied, which is worse than having no switch.
 *
 * A UI-level assertion ("the switch is off") would not catch that. These tests assert the two SDK
 * calls themselves, on mocks of the real SDK objects: if the collection switches stop being
 * flipped, they fail.
 */
class FirebaseTelemetryConsentTest {
    private val analytics = mockk<FirebaseAnalytics>(relaxed = true)
    private val crashlytics = mockk<FirebaseCrashlytics>(relaxed = true)

    @Test
    fun `a freshly constructed backend starts opted out and says so to both SDKs`() {
        val telemetry = FirebaseTelemetry(analytics, crashlytics)

        assertFalse("opt-in default: nothing may be collected before the user answers", telemetry.isEnabled)
        verify(exactly = 1) { analytics.setAnalyticsCollectionEnabled(false) }
        verify(exactly = 1) { crashlytics.setCrashlyticsCollectionEnabled(false) }
    }

    @Test
    fun `granting consent turns both SDK switches on`() {
        val telemetry = FirebaseTelemetry(analytics, crashlytics)
        clearMocks(analytics, crashlytics)

        telemetry.setCollectionEnabled(true)

        assertTrue(telemetry.isEnabled)
        verify(exactly = 1) { analytics.setAnalyticsCollectionEnabled(true) }
        verify(exactly = 1) { crashlytics.setCrashlyticsCollectionEnabled(true) }
    }

    @Test
    fun `withdrawing consent turns both SDK switches off again`() {
        val telemetry = FirebaseTelemetry(analytics, crashlytics)
        telemetry.setCollectionEnabled(true)
        clearMocks(analytics, crashlytics)

        telemetry.setCollectionEnabled(false)

        assertFalse(telemetry.isEnabled)
        verify(exactly = 1) { analytics.setAnalyticsCollectionEnabled(false) }
        verify(exactly = 1) { crashlytics.setCrashlyticsCollectionEnabled(false) }
    }

    @Test
    fun `an opted-out backend drops events and crashes instead of handing them to the SDKs`() {
        val telemetry = FirebaseTelemetry(analytics, crashlytics)
        clearMocks(analytics, crashlytics)

        telemetry.event("checkout", mapOf("item_count" to 1))
        telemetry.screenView("Checkout")
        telemetry.crash(IllegalStateException("boom"), fatal = true)

        verify(exactly = 0) { analytics.logEvent(any(), any()) }
        verify(exactly = 0) { crashlytics.recordException(any<Throwable>()) }
        verify(exactly = 0) { crashlytics.log(any<String>()) }
    }
}
