package io.sanato.updatechecker

import android.content.Context
import android.content.pm.PackageManager
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ManifestPermissionsTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    /**
     * Regression: on Android 14+, `Request.setNotificationVisibility(VISIBILITY_HIDDEN)` is
     * rejected unless the caller declares `android.permission.DOWNLOAD_WITHOUT_NOTIFICATION`;
     * `DownloadManager.enqueue()` then throws
     * `SecurityException: Invalid value for visibility: 2` and takes the host process down.
     *
     * `ApkDownloader` deliberately keeps hidden visibility (a visible completion notification is
     * a one-tap install path around `ApkVerifier`), so the library manifest has to request the
     * permission for every host instead of making each host remember it.
     */
    @Test
    fun `manifest requests DOWNLOAD_WITHOUT_NOTIFICATION for hidden downloads`() {
        val packageInfo =
            context.packageManager.getPackageInfo(
                context.packageName,
                PackageManager.GET_PERMISSIONS,
            )
        val requested = packageInfo.requestedPermissions?.toList().orEmpty()

        assertTrue(
            "missing android.permission.DOWNLOAD_WITHOUT_NOTIFICATION in merged manifest: $requested",
            requested.contains("android.permission.DOWNLOAD_WITHOUT_NOTIFICATION"),
        )
    }
}
