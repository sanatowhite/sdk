package io.sanato.updatechecker

import android.app.DownloadManager
import android.content.Context
import android.content.ContextWrapper
import androidx.test.core.app.ApplicationProvider
import io.mockk.every
import io.mockk.mockk
import io.mockk.slot
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ApkDownloaderTest {
    private val base: Context = ApplicationProvider.getApplicationContext()

    private fun info() =
        UpdateInfo(
            versionCode = 7,
            versionName = "1.0.1",
            apkUrl = "https://example.com/app.apk",
            sha256 = "abc",
            releaseNotes = "",
            force = false,
        )

    @Test
    fun `target file name is derived from versionCode`() {
        assertEquals("update-7.apk", ApkDownloader.targetFileName(info()))
    }

    /**
     * Regression: `VISIBILITY_VISIBLE_NOTIFY_COMPLETED` is the one mode that posts a system
     * "download complete" notification, and `setVisibleInDownloadsUi` defaults to visible — so a
     * download whose bytes failed this SDK's verification was still one tap away from the system
     * installer, entirely bypassing the check. The task must be invisible to the user; the only
     * "you can install now" signal is the host's own UI.
     */
    @Test
    fun `enqueue keeps the download out of the system notification and downloads UI`() {
        val downloadManager = mockk<DownloadManager>(relaxed = true)
        val request = slot<DownloadManager.Request>()
        every { downloadManager.enqueue(capture(request)) } returns 42L

        ApkDownloader.enqueue(contextWith(downloadManager), info())

        // Neither value has a public getter (`isVisibleInDownloadsUi()`/`getNotificationVisibility()`
        // are hidden API), so the request's own fields are read directly — the same fields the
        // download provider turns into "post a completed notification" and "show me in Downloads".
        assertEquals(
            DownloadManager.Request.VISIBILITY_HIDDEN,
            request.captured.field("mNotificationVisibility"),
        )
        assertEquals(
            "a visible DownloadManager entry is an install path around our verification",
            false,
            request.captured.field("mIsVisibleInDownloadsUi"),
        )
    }

    private fun DownloadManager.Request.field(name: String): Any? =
        DownloadManager.Request::class.java.getDeclaredField(name).apply { isAccessible = true }.get(this)

    private fun contextWith(downloadManager: DownloadManager): Context =
        object : ContextWrapper(base) {
            override fun getSystemService(name: String): Any? =
                if (name == Context.DOWNLOAD_SERVICE) downloadManager else super.getSystemService(name)
        }
}
