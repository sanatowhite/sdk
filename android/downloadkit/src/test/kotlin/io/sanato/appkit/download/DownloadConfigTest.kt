package io.sanato.appkit.download

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File

/**
 * Storage location + credential persistence. Both are security properties, so
 * they are asserted here as observable facts (where the directory is, what the
 * sidecar file contains) rather than through internals.
 */
@RunWith(RobolectricTestRunner::class)
class DownloadConfigTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private val context: Context get() = ApplicationProvider.getApplicationContext()

    @After
    fun tearDown() {
        Downloader.resetForTesting()
    }

    @Test
    fun `the default download directory is inside internal storage`() {
        val config = DownloadConfig.default(context)

        // On API 24-28 `/sdcard/Android/data/<pkg>/...` is readable by any app
        // holding READ_EXTERNAL_STORAGE, and the directory holds `.meta` files.
        assertTrue(
            "expected ${config.downloadDir} to be inside ${context.filesDir}",
            config.downloadDir.canonicalPath.startsWith(context.filesDir.canonicalPath + File.separator),
        )
    }

    @Test
    fun `a directory under the app's external files dirs is reported as external`() {
        val external = requireNotNull(context.getExternalFilesDir(null))

        assertTrue(DownloadConfig.isOnExternalStorage(context, File(external, "downloadkit")))
        assertFalse(DownloadConfig.isOnExternalStorage(context, File(context.filesDir, "downloadkit")))
    }

    @Test
    fun `credential headers are not written to the meta file outside internal storage`() {
        val downloadDir = File(requireNotNull(context.getExternalFilesDir(null)), "downloadkit-${System.nanoTime()}")
        val downloader = Downloader(context, DownloadConfig(downloadDir = downloadDir, notificationsEnabled = false))

        val meta = enqueueAndAwaitMeta(downloader, downloadDir, headers = CREDENTIALS)

        val persisted = meta.readText()
        assertFalse(
            "the bearer token must never reach the `.meta` sidecar: $persisted",
            persisted.contains("super-secret"),
        )
        assertFalse(persisted.contains("Authorization", ignoreCase = true))
        assertFalse(persisted.contains("Cookie", ignoreCase = true))
        // Not a credential header, so it must survive — the policy removes
        // secrets, not everything the caller passed.
        assertTrue(persisted.contains("X-Trace-Id"))

        downloader.cancelAll()
    }

    @Test
    fun `credential headers are still persisted inside internal storage`() {
        val downloadDir = File(context.filesDir, "downloadkit-${System.nanoTime()}")
        val downloader = Downloader(context, DownloadConfig(downloadDir = downloadDir, notificationsEnabled = false))

        val meta = enqueueAndAwaitMeta(downloader, downloadDir, headers = CREDENTIALS)

        // No over-redaction: an internal-only directory is exactly where a
        // checkpoint may keep the header so a restart can resume the transfer.
        assertTrue(meta.readText().contains("Bearer super-secret"))

        downloader.cancelAll()
    }

    /** `enqueue` only posts an event; the loop writes the sidecar asynchronously. */
    private fun enqueueAndAwaitMeta(
        downloader: Downloader,
        downloadDir: File,
        headers: Map<String, String>,
    ): File {
        val url = "https://example.invalid/secret.bin"
        val fileName = "secret.bin"
        downloader.enqueue(DownloadRequest(url = url, fileName = fileName, headers = headers))

        val meta = File(downloadDir, "${taskIdFor(url, fileName)}.meta")
        runBlocking {
            withTimeout(5_000) {
                while (!meta.exists()) delay(10)
            }
        }
        return meta
    }

    private companion object {
        val CREDENTIALS =
            mapOf(
                "Authorization" to "Bearer super-secret",
                "Cookie" to "session=super-secret",
                "X-Trace-Id" to "abc",
            )
    }
}
