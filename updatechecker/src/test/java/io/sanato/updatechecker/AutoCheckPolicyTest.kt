package io.sanato.updatechecker

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.time.Instant
import java.util.TimeZone

/**
 * The once-a-day rule and the skipped version, driven the way a host has to drive them: an
 * injected clock plus a replaceable store. No Robolectric — [AutoCheckPolicy] owns no Android
 * type itself, only its default [SharedPreferencesAutoCheckStore] does.
 *
 * The key these tests pin is that the throttle is a **calendar-day string**, not an elapsed
 * interval: either side of local midnight is two different days, and a clock that jumps
 * backwards is just another day, never "locked out until tomorrow".
 */
class AutoCheckPolicyTest {
    private lateinit var savedTimeZone: TimeZone

    private val lateNight = Instant.parse("2026-03-07T23:59:00Z").toEpochMilli()
    private val afterMidnight = Instant.parse("2026-03-08T00:01:00Z").toEpochMilli()

    @Before
    fun setUp() {
        // The key is built in the device's local zone, by design. Pin it so the day arithmetic
        // below is the same on every machine and CI runner.
        savedTimeZone = TimeZone.getDefault()
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
    }

    @After
    fun tearDown() {
        TimeZone.setDefault(savedTimeZone)
    }

    private fun policy(
        store: AutoCheckStore = InMemoryAutoCheckStore(),
        clock: () -> Long,
    ) = AutoCheckPolicy(store = store, now = clock)

    @Test
    fun `the first ever check is allowed`() {
        assertTrue(policy(clock = { lateNight }).shouldAutoCheck())
    }

    @Test
    fun `a second check on the same day is suppressed`() {
        val store = InMemoryAutoCheckStore()
        policy(store, clock = { lateNight }).markAutoChecked()

        // 30 seconds later, still the 7th: the same day key, so no second check.
        assertFalse(policy(store, clock = { lateNight + 30_000L }).shouldAutoCheck())
        assertEquals("2026-03-07", policy(store, clock = { lateNight }).lastAutoCheckDay)
    }

    @Test
    fun `asking does not consume the day, only marking does`() {
        val store = InMemoryAutoCheckStore()
        val subject = policy(store, clock = { lateNight })

        assertTrue(subject.shouldAutoCheck())
        assertTrue(subject.shouldAutoCheck()) // a launch that decided not to check keeps the budget
        assertNull(store.lastAutoCheckDay)
    }

    @Test
    fun `crossing local midnight allows a new check`() {
        val store = InMemoryAutoCheckStore()
        policy(store, clock = { lateNight }).markAutoChecked()

        assertTrue(policy(store, clock = { afterMidnight }).shouldAutoCheck())
    }

    @Test
    fun `the clock moving backwards does not lock checks out`() {
        val store = InMemoryAutoCheckStore()
        policy(store, clock = { afterMidnight }).markAutoChecked()

        // A different day key, so the check runs again. The alternative — "ignore anything older
        // than the stored day" — needs a real timestamp, and would leave a device whose clock was
        // wrong for a moment unable to check until real time caught up.
        assertTrue(policy(store, clock = { lateNight }).shouldAutoCheck())
    }

    @Test
    fun `skipping a version is readable back without inspecting SharedPreferences`() {
        val store = InMemoryAutoCheckStore()
        assertNull(policy(store, clock = { lateNight }).skippedVersionCode)

        policy(store, clock = { lateNight }).skipVersion(42L)
        assertEquals(42L, policy(store, clock = { lateNight }).skippedVersionCode)

        policy(store, clock = { lateNight }).skipVersion(50L) // the newest skip wins
        assertEquals(50L, policy(store, clock = { lateNight }).skippedVersionCode)
    }
}
