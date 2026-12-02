package io.sanato.updatechecker

import android.app.Activity
import android.app.AlertDialog
import android.app.Application
import android.app.DownloadManager
import android.os.Looper
import android.provider.Settings
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlertDialog

/**
 * The forced-update path, driven through the real `AlertDialog` and the real activity lifecycle
 * (Robolectric's controller supplies the callbacks the fix depends on).
 *
 * Regression under test: when "install unknown apps" had not been granted, the positive button
 * dismissed the dialog, opened the settings page and never came back — one tap on "update now"
 * was enough to bypass a forced update. `startActivity` was unguarded too, so a device whose
 * settings app does not handle `ACTION_MANAGE_UNKNOWN_APP_SOURCES` crashed the host.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdateDialogPresenterTest {
    private val application: Application = ApplicationProvider.getApplicationContext()
    private lateinit var controller: ActivityController<Activity>
    private lateinit var activity: Activity
    private val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = "abc", force = true)

    @Before
    fun setUp() {
        controller = Robolectric.buildActivity(Activity::class.java).setup()
        activity = controller.get()
    }

    @After
    fun tearDown() {
        controller.pause().stop().destroy()
    }

    @Test
    fun `a forced update comes back after the user returns from the unknown-sources setting`() {
        shadowOf(application.packageManager).setCanRequestPackageInstalls(false)

        UpdateDialogPresenter.show(activity, info)
        val first = ShadowAlertDialog.getLatestAlertDialog()
        assertNotNull(first)
        clickPositive(first!!)

        assertEquals(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            shadowOf(activity).nextStartedActivity?.action,
        )
        assertEquals("no download may start before the permission is granted", 0, requestCount())

        // The user went to the settings page and came back — still without granting it.
        controller.pause().resume()
        shadowOf(Looper.getMainLooper()).idle()

        val afterReturn = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(
            "a forced update must re-prompt when the user comes back without granting it",
            afterReturn !== first && afterReturn?.isShowing == true,
        )
    }

    @Test
    fun `the download starts when the permission is granted while the user was away`() {
        shadowOf(application.packageManager).setCanRequestPackageInstalls(false)
        UpdateDialogPresenter.show(activity, info)
        clickPositive(ShadowAlertDialog.getLatestAlertDialog()!!)
        assertEquals(0, requestCount())

        shadowOf(application.packageManager).setCanRequestPackageInstalls(true)
        controller.pause().resume()
        shadowOf(Looper.getMainLooper()).idle()

        assertEquals("returning with the permission granted must continue the update", 1, requestCount())
    }

    @Test
    fun `a settings intent nobody can handle does not swallow the update`() {
        shadowOf(application.packageManager).setCanRequestPackageInstalls(false)
        // From here Robolectric throws ActivityNotFoundException for any unresolvable intent.
        shadowOf(application).checkActivities(true)

        UpdateDialogPresenter.show(activity, info)
        val first = ShadowAlertDialog.getLatestAlertDialog()
        assertNotNull(first)
        clickPositive(first!!)

        val afterFailure = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(
            "an unhandleable settings intent must put the dialog back, not leave the user with nothing",
            afterFailure != null && afterFailure.isShowing,
        )
        assertNull(shadowOf(activity).nextStartedActivity)
        assertEquals(0, requestCount())
    }

    @Test
    fun `the ordinary path enqueues a download when the permission is already granted`() {
        shadowOf(application.packageManager).setCanRequestPackageInstalls(true)

        UpdateDialogPresenter.show(activity, info)
        clickPositive(ShadowAlertDialog.getLatestAlertDialog()!!)

        assertEquals(1, requestCount())
        assertNull("no detour through the settings page", shadowOf(activity).nextStartedActivity)
    }

    private fun clickPositive(dialog: AlertDialog) {
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun requestCount(): Int =
        shadowOf(application.getSystemService(DownloadManager::class.java)).requestCount
}
