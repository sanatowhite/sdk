package io.sanato.hostcheck.safemode

import io.sanato.appkit.safemode.HoldToUnlockDetector
import io.sanato.appkit.safemode.SafeModeLockState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.reflect.KVisibility

/**
 * Deliberately written the way a host app (or the capability-matrix demo) has to consume
 * `:safemodekit`: construct the pure state machines, inject the clock, assert the transition.
 * Nothing below touches the module's internal surface, and the package is not the module's —
 * so if this file compiles and passes, a consumer can do the same.
 *
 * Both classes are the module's real rules ([io.sanato.appkit.safemode.SafeMode] is only the
 * Android-bound facade), which is why they are public instead of reachable-but-hidden.
 */
class SafeModeHostSurfaceTest {
    private var clock = 1_000L

    @Test
    fun `the pure state machines are part of the published surface`() {
        // `internal` compiles to a bytecode-public class, so neither javap nor Java reflection
        // can tell the difference; the Kotlin metadata can. This is the assertion that fails
        // (with the classes' own methods becoming uncallable for a host) if one of them is
        // made `internal` again.
        assertEquals(KVisibility.PUBLIC, SafeModeLockState::class.visibility)
        assertEquals(KVisibility.PUBLIC, HoldToUnlockDetector::class.visibility)
    }

    @Test
    fun `a host can drive locked to unlocked and back through the grace period`() {
        val graceMs = 60_000L
        val state = SafeModeLockState(graceMs = { graceMs }, now = { clock })

        assertTrue(state.isLocked) // a fresh instance is locked: process death lands on the decoy
        state.unlock()
        assertFalse(state.isLocked)

        assertFalse(state.onAppBackgrounded()) // inside the grace period: only records the departure
        clock += graceMs - 1
        assertFalse(state.onAppForegrounded())
        assertFalse(state.isLocked)

        assertFalse(state.onAppBackgrounded())
        clock += graceMs // exactly the grace period elapsed: this return locks
        assertTrue(state.onAppForegrounded())
        assertTrue(state.isLocked)
    }

    @Test
    fun `a host can prove keep-alive postpones the lock instead of cancelling it`() {
        val state = SafeModeLockState(now = { clock })
        state.unlock()

        state.postponeBackground()
        assertFalse(state.isLocked) // still unlocked while the host says "keep playing"
        clock += 5_000L
        assertTrue(state.onKeepAliveEnded()) // and it locks as soon as keep-alive ends
        assertTrue(state.isLocked)
    }

    @Test
    fun `a 1500 ms hold fires exactly once, while the finger is still down`() {
        val detector = HoldToUnlockDetector(triggerPx = 128f, holdMs = 1_500L)

        detector.onDown(atTop = true, y = 0f, t = 0L)
        detector.onMove(y = 300f, t = 100L) // past the trigger, the timing starts here
        assertFalse(detector.consumeIfSatisfied(1_599L))

        assertTrue(detector.consumeIfSatisfied(1_600L))
        assertFalse(detector.consumeIfSatisfied(1_601L)) // same gesture, no second fire
        assertFalse(detector.onUp(2_000L)) // and the release is silent too
    }
}
