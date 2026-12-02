package io.sanato.updatechecker

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.TimeZone

/**
 * The production store: the same `SharedPreferences` file and key names earlier versions used,
 * now reachable through [AutoCheckPolicy]/[SharedPreferencesAutoCheckStore] instead of only
 * through module-internal code.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdateCheckPrefsTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()

    private val day1 = 1_700_000_000_000L
    private val sameDayLater = day1 + 3_600_000L
    private val nextDay = day1 + 24L * 3_600_000L

    private lateinit var savedTimeZone: TimeZone

    @Before
    fun setUp() {
        // The throttle key is a local calendar day, so the fixture arithmetic depends on the
        // zone the tests run in. Pin it to UTC to stay deterministic across machines/CI.
        savedTimeZone = TimeZone.getDefault()
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
    }

    @After
    fun tearDown() {
        TimeZone.setDefault(savedTimeZone)
    }

    private fun policyAt(millis: Long) = AutoCheckPolicy(SharedPreferencesAutoCheckStore(context), now = { millis })

    @Test
    fun `the default store keeps the day and the skipped version across policy instances`() {
        policyAt(day1).markAutoChecked()
        policyAt(day1).skipVersion(42L)

        // A fresh policy (i.e. the next process) reads both facts back.
        val next = AutoCheckPolicy(context)
        assertEquals(true, next.lastAutoCheckDay != null)
        assertEquals(42L, next.skippedVersionCode)
        assertFalse(policyAt(sameDayLater).shouldAutoCheck())
        assertTrue(policyAt(nextDay).shouldAutoCheck())
    }

    @Test
    fun `the day is still stored under the pre-public file name and key`() {
        // An app that upgrades from a version where this lived in an internal object must keep
        // its throttle — renaming either the prefs file or the key would silently let every
        // install check once more the first time it launches after the upgrade.
        policyAt(day1).markAutoChecked()

        val raw = context.getSharedPreferences("io.sanato.updatechecker.prefs", Context.MODE_PRIVATE)
        assertEquals("2023-11-14", raw.getString("last_auto_check_date", null))
        assertEquals(
            "io.sanato.updatechecker.prefs",
            SharedPreferencesAutoCheckStore.DEFAULT_PREFS_NAME,
        )
    }

    @Test
    fun `no skipped version by default`() {
        assertNull(AutoCheckPolicy(context).skippedVersionCode)
    }

    @Test
    fun `the module-internal adapter still delegates to the policy`() {
        // Nothing in the SDK was rewritten to go through the public type; these four are what
        // UpdateChecker and the update dialog call. If the adapter ever stops delegating, a host
        // reading through AutoCheckPolicy would see a different answer than the SDK acts on.
        assertTrue(UpdateCheckPrefs.shouldAutoCheck(context, day1))
        UpdateCheckPrefs.markChecked(context, day1)
        UpdateCheckPrefs.skipVersion(context, 7L)

        assertFalse(UpdateCheckPrefs.shouldAutoCheck(context, sameDayLater))
        assertEquals(7L, UpdateCheckPrefs.skippedVersionCode(context))
        assertEquals(7L, AutoCheckPolicy(context).skippedVersionCode)
        assertEquals("2023-11-14", AutoCheckPolicy(context).lastAutoCheckDay)
        assertFalse(policyAt(sameDayLater).shouldAutoCheck())
    }
}
