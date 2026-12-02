package io.sanato.appkit.core.telemetry

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * "Share diagnostics" used to be a switch that changed nothing: `CompositeTelemetry` forwarded
 * every signal to every backend regardless of what the user chose, and every backend hardcoded
 * `isEnabled = true`. That is worse than having no switch at all — the UI promises something the
 * code does not do.
 *
 * These tests pin the *fan-out* half of the contract (a consented-off composite stops calling
 * backends at all, and tells each backend to stop collecting). The SDK-facing half lives in
 * `:telemetry-firebase`'s `FirebaseTelemetryConsentTest`.
 */
class CompositeTelemetryConsentTest {
    private class RecordingBackend : Telemetry {
        override var isEnabled = true
        override var isConsentScoped = true
        val collectionCalls = mutableListOf<Boolean>()
        val signals = mutableListOf<String>()

        override fun setCollectionEnabled(enabled: Boolean) {
            collectionCalls += enabled
            isEnabled = enabled
        }

        override fun event(
            name: String,
            params: Map<String, Any?>,
        ) {
            signals += "event:$name"
        }

        override fun screenView(screenName: String) {
            signals += "screenView:$screenName"
        }

        override fun startup(report: StartupReport) {
            signals += "startup"
        }

        override fun frame(report: FrameReport) {
            signals += "frame"
        }

        override fun networkRequest(report: NetworkRequestReport) {
            signals += "networkRequest"
        }

        override fun crash(
            throwable: Throwable,
            fatal: Boolean,
        ) {
            signals += "crash:fatal=$fatal"
        }

        override fun anr(report: AnrReport) {
            signals += "anr"
        }
    }

    private class ThrowingOnConsentBackend : Telemetry by NoOpTelemetry {
        override fun setCollectionEnabled(enabled: Boolean): Unit = throw IllegalStateException("boom")
    }

    private fun Telemetry.emitEverySignal() {
        event("app_open")
        screenView("Home")
        startup(StartupReport(LaunchType.COLD, timeToInitialDisplayMillis = 120))
        frame(FrameReport("Home", totalFrames = 10, jankyFrames = 1, jankyFrameRatio = 0.1f))
        networkRequest(NetworkRequestReport("/v1/items/{id}", "GET", 200, 42, failed = false))
        crash(IllegalStateException("boom"), fatal = true)
        anr(AnrReport(AnrSource.EXIT_INFO))
    }

    @Test
    fun `withdrawing consent is forwarded to every backend and stops the fan-out`() {
        val first = RecordingBackend()
        val second = RecordingBackend()
        val composite = CompositeTelemetry(setOf(first, second))

        composite.setCollectionEnabled(false)

        assertEquals("every backend must be told", listOf(false), first.collectionCalls)
        assertEquals("every backend must be told", listOf(false), second.collectionCalls)
        assertFalse(composite.isEnabled)

        composite.emitEverySignal()

        // Nothing at all — including the crash. "Crashes are never sampled" is about sampling;
        // a user who withdrew consent did not agree to crash reports either.
        assertEquals(emptyList<String>(), first.signals)
        assertEquals(emptyList<String>(), second.signals)
    }

    @Test
    fun `restoring consent turns the fan-out back on`() {
        val backend = RecordingBackend()
        val composite = CompositeTelemetry(setOf(backend))
        composite.setCollectionEnabled(false)

        composite.setCollectionEnabled(true)
        composite.event("app_open")

        assertEquals(listOf(false, true), backend.collectionCalls)
        assertTrue(composite.isEnabled)
        assertEquals(listOf("event:app_open"), backend.signals)
    }

    @Test
    fun `a host that never wires consent keeps the previous behaviour`() {
        val backend = RecordingBackend()
        val composite = CompositeTelemetry(setOf(backend))

        composite.event("app_open")

        assertTrue("no consent wiring must not silently disable telemetry", composite.isEnabled)
        assertEquals(listOf("event:app_open"), backend.signals)
    }

    @Test
    fun `a local-only backend keeps receiving signals while consent is withdrawn`() {
        // RingLogBuffer / LogcatTelemetry: memory-only, only ever handed over by an explicit user
        // action in the feedback screen. Silencing them would produce an empty attachment, not more
        // privacy — the demo's core-telemetry-hilt row asserts exactly this fan-out.
        val localBuffer = RecordingBackend().apply { isConsentScoped = false }
        val remote = RecordingBackend()
        val composite = CompositeTelemetry(setOf(localBuffer, remote))

        composite.setCollectionEnabled(false)
        composite.event("app_open")

        assertEquals(listOf("event:app_open"), localBuffer.signals)
        assertEquals(emptyList<String>(), remote.signals)
        assertTrue("a local backend being on keeps the composite usable", composite.isEnabled)
    }

    @Test
    fun `a backend throwing on the consent call does not stop the others`() {
        val healthy = RecordingBackend()
        val composite = CompositeTelemetry(setOf(ThrowingOnConsentBackend(), healthy))

        composite.setCollectionEnabled(false)

        assertEquals(listOf(false), healthy.collectionCalls)
    }

    @Test
    fun `a backend that cannot switch collection still receives the events`() {
        // NoOpTelemetry/LogcatTelemetry have nothing to switch off; the composite must not treat
        // "this backend has no collection switch" as "this backend is opted out".
        val recording = RecordingBackend()
        val composite = CompositeTelemetry(setOf(NoOpTelemetry, recording))

        composite.setCollectionEnabled(true)
        composite.event("app_open")

        assertEquals(listOf("event:app_open"), recording.signals)
    }
}
