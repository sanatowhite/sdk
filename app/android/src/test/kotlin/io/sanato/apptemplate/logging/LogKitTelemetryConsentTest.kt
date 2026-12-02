package io.sanato.apptemplate.logging

import io.sanato.appkit.core.telemetry.AnrReport
import io.sanato.appkit.core.telemetry.AnrSource
import io.sanato.appkit.core.telemetry.DiagnosticLevel
import io.sanato.appkit.core.telemetry.DiagnosticLogSink
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * `LogKitTelemetry` used to hardcode `isEnabled = true` with a comment saying consent gating was
 * out of scope — so a user who turned "Share diagnostics" off kept filling the on-device log with
 * telemetry lines. The switch is only real if *both* sinks honour it, not just Firebase.
 *
 * The sink is injected, so "did anything actually get written" is asserted directly instead of
 * through `LogKit`'s `@JvmStatic` object (which mockk cannot intercept reliably).
 */
class LogKitTelemetryConsentTest {
    private class RecordingSink : DiagnosticLogSink {
        val entries = mutableListOf<String>()

        override fun log(
            level: DiagnosticLevel,
            tag: String,
            message: String,
            throwable: Throwable?,
        ) {
            entries += "$level $tag $message"
        }
    }

    private val sink = RecordingSink()

    @Test
    fun `a freshly constructed backend writes nothing`() {
        val telemetry = LogKitTelemetry(logSink = sink)

        assertFalse(telemetry.isEnabled)
        telemetry.event("checkout", mapOf("item_count" to 1))
        telemetry.screenView("Checkout")
        telemetry.crash(IllegalStateException("boom"), fatal = true)
        telemetry.anr(AnrReport(AnrSource.EXIT_INFO))

        assertEquals(emptyList<String>(), sink.entries)
    }

    @Test
    fun `consent turns the log sink on`() {
        val telemetry = LogKitTelemetry(logSink = sink)

        telemetry.setCollectionEnabled(true)
        telemetry.screenView("Checkout")

        assertTrue(telemetry.isEnabled)
        assertEquals(listOf("INFO Telemetry screenView: Checkout"), sink.entries)
    }

    @Test
    fun `withdrawing consent silences the log sink again`() {
        val telemetry = LogKitTelemetry(logSink = sink)
        telemetry.setCollectionEnabled(true)
        telemetry.screenView("Before")

        telemetry.setCollectionEnabled(false)
        telemetry.screenView("After")

        assertEquals(listOf("INFO Telemetry screenView: Before"), sink.entries)
    }
}
