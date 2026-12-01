package io.sanato.updatechecker

import android.app.DownloadManager
import android.content.Context
import android.content.ContextWrapper
import android.database.MatrixCursor
import androidx.test.core.app.ApplicationProvider
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * `DownloadManager` is replaced with a mock here on purpose: Robolectric's own
 * `ShadowDownloadManager` always answers a query for an id it recorded on
 * `enqueue`, so it cannot express "the row is gone" — the exact case these
 * tests are about.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdateDownloaderTest {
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

    private fun contextWith(downloadManager: DownloadManager): Context =
        object : ContextWrapper(base) {
            override fun getSystemService(name: String): Any? =
                if (name == Context.DOWNLOAD_SERVICE) downloadManager else super.getSystemService(name)
        }

    private fun emptyDownloadCursor(): MatrixCursor =
        MatrixCursor(
            arrayOf(
                DownloadManager.COLUMN_STATUS,
                DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR,
                DownloadManager.COLUMN_TOTAL_SIZE_BYTES,
            ),
        )

    /**
     * Regression: a missing row was reported as `STATUS_RUNNING`, so the flow
     * emitted `InProgress` every 500 ms forever — never `Failed`, never
     * completing — and `:feature-update`'s modal `Downloading` dialog has no
     * escape hatch. The timeout is virtual-time bounded under `runTest`, so the
     * unfixed version fails here instead of hanging the build.
     */
    @Test
    fun `a download row that disappears ends the polling with Failed`() =
        runTest {
            val downloadManager = mockk<DownloadManager>(relaxed = true)
            every { downloadManager.enqueue(any()) } returns 42L
            every { downloadManager.query(any()) } returns emptyDownloadCursor()

            val states =
                withTimeoutOrNull(5_000) {
                    UpdateDownloader(contextWith(downloadManager)).download(info()).toList()
                }

            assertNotNull("polling must terminate when the row is gone", states)
            assertTrue(
                "expected Failed as the terminal state, got ${states!!.last()}",
                states.last() is UpdateDownloadState.Failed,
            )
        }

    /** Existing behaviour: a real progress row keeps the flow in `InProgress` and polling. */
    @Test
    fun `a running download row keeps reporting progress and does not end`() =
        runTest {
            val downloadManager = mockk<DownloadManager>(relaxed = true)
            every { downloadManager.enqueue(any()) } returns 42L
            every { downloadManager.query(any()) } answers {
                MatrixCursor(
                    arrayOf(
                        DownloadManager.COLUMN_STATUS,
                        DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR,
                        DownloadManager.COLUMN_TOTAL_SIZE_BYTES,
                    ),
                ).apply {
                    addRow(arrayOf<Any>(DownloadManager.STATUS_RUNNING, 100L, 1_000L))
                }
            }
            val downloader = UpdateDownloader(contextWith(downloadManager))
            val states = mutableListOf<UpdateDownloadState>()

            val terminated = withTimeoutOrNull(2_000) { downloader.download(info()).collect { states += it } }

            assertNull("a running download must keep polling, not end", terminated)
            assertTrue(
                "expected a progress report, got $states",
                states.contains(UpdateDownloadState.InProgress(100L, 1_000L)),
            )
        }

    /**
     * Regression: the destination name is deterministic, and DownloadManager fails
     * a task outright (ERROR_FILE_ALREADY_EXISTS, 1009) when the destination
     * already exists — so a second `enqueue` for the same versionCode used to be a
     * permanent failure. The file must be gone *before* `enqueue` is called, not
     * after.
     */
    @Test
    fun `enqueue removes a leftover target file for the same version before enqueueing`() {
        val downloadManager = mockk<DownloadManager>(relaxed = true)
        val request = info()
        val stale = ApkDownloader.downloadedFile(base, request)
        stale.parentFile?.mkdirs()
        stale.writeText("bytes of a previous attempt")
        every { downloadManager.enqueue(any()) } answers {
            assertFalse("the stale target must be gone by the time enqueue runs", stale.exists())
            42L
        }

        val downloadId = ApkDownloader.enqueue(contextWith(downloadManager), request)

        assertEquals(42L, downloadId)
        assertFalse(stale.exists())
    }
}
