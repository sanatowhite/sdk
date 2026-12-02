package io.sanato.updatechecker

import android.app.Application
import android.app.DownloadManager
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.database.MatrixCursor
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkObject
import io.mockk.unmockkAll
import io.mockk.verify
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * `UpdateDownloadReceiver` is the delivery path that ends in an APK install, so it gets tested
 * by invoking `onReceive` the way the platform does (on the main thread, with a `DOWNLOAD_COMPLETE`
 * intent) rather than by driving a real broadcast.
 *
 * `DownloadManager` is a mock here for the same reason as [UpdateDownloaderTest]: the real shadow
 * records what was enqueued and cannot express the exact cursor this path reads.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdateDownloadReceiverTest {
    private val application: Application = ApplicationProvider.getApplicationContext()
    private val downloadManager = mockk<DownloadManager>(relaxed = true)
    private val downloadId = 4242L
    private val releaseCert = ApkFixtures.cert("release")

    private val context: Context =
        object : ContextWrapper(application) {
            override fun getSystemService(name: String): Any? =
                if (name == Context.DOWNLOAD_SERVICE) downloadManager else super.getSystemService(name)
        }

    @Before
    fun setUp() {
        ApkFixtures.resetFileProviderCache()
        every { downloadManager.query(any()) } returns successfulDownloadCursor()
        ApkFixtures.installApp(application, versionCode = 7, signers = arrayOf(releaseCert))
    }

    @After
    fun tearDown() {
        unmockkAll()
    }

    /**
     * Regression: a failed verification used to leave the downloaded bytes in external storage
     * *and* leave the DownloadManager task in place. `VISIBILITY_VISIBLE_NOTIFY_COMPLETED` then
     * posted a system "download complete" notification, so the user could tap it and install
     * exactly the bytes this SDK had just refused.
     */
    @Test
    fun `a failed verification deletes the file and forgets the download`() {
        val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = "0".repeat(64))
        val apk = ApkFixtures.writeDownloadedApk(application, info)
        ApkFixtures.archive(application, apk, versionCode = 8, signers = arrayOf(releaseCert))

        UpdateDownloadReceiver(info, downloadId).onReceive(context, completeIntent())

        assertTrue(
            "the refused bytes must not survive the rejection",
            ApkFixtures.awaitUntil { !apk.exists() },
        )
        verify { downloadManager.remove(downloadId) }
        assertNull("nothing may be installed", shadowOf(application).peekNextStartedActivity())
    }

    /** Same guarantee for the *identity* half: a wrong signer is a rejection, not a warning. */
    @Test
    fun `an apk signed by someone else is deleted and never installed`() {
        val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = "0".repeat(64))
        val apk = ApkFixtures.writeDownloadedApk(application, info)
        ApkFixtures.archive(application, apk, versionCode = 8, signers = arrayOf(ApkFixtures.cert("attacker")))

        UpdateDownloadReceiver(info, downloadId).onReceive(context, completeIntent())

        assertTrue(ApkFixtures.awaitUntil { !apk.exists() })
        verify { downloadManager.remove(downloadId) }
        assertNull(shadowOf(application).peekNextStartedActivity())
    }

    /**
     * Regression: `onReceive` runs on the main thread, and it used to SHA-256 the whole APK right
     * there. A large package on slow storage is an ANR; the fix moves verification to a worker
     * and reports completion through `goAsync()`.
     */
    @Test
    fun `verification does not run on the main thread`() {
        val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = "0".repeat(64))
        val apk = ApkFixtures.writeDownloadedApk(application, info)
        ApkFixtures.archive(application, apk, versionCode = 8, signers = arrayOf(releaseCert))
        val verifyingThread = AtomicReference<Thread>()
        val verified = CountDownLatch(1)
        mockkObject(Sha256Verifier)
        every { Sha256Verifier.matches(any(), any()) } answers {
            verifyingThread.set(Thread.currentThread())
            verified.countDown()
            false
        }

        UpdateDownloadReceiver(info, downloadId).onReceive(context, completeIntent())

        assertTrue("verification never ran", verified.await(5, TimeUnit.SECONDS))
        assertNotNull(verifyingThread.get())
        // Compared by thread identity, not by name: Robolectric's main thread is called
        // "SDK 34 Main Thread", so a name check would pass even with the bug in place.
        assertNotSame(
            "SHA-256 must not run on the receiver's (main) thread",
            Looper.getMainLooper().thread,
            verifyingThread.get(),
        )
    }

    /** The happy path still ends in an install intent, from a copy other apps cannot rewrite. */
    @Test
    fun `a verified apk is handed to the installer from private storage`() {
        val bytes = "the bytes of an apk".toByteArray()
        val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = ApkFixtures.sha256(bytes))
        val apk = ApkFixtures.writeDownloadedApk(application, info, bytes)
        ApkFixtures.archive(application, apk, versionCode = 8, signers = arrayOf(releaseCert))

        UpdateDownloadReceiver(info, downloadId).onReceive(context, completeIntent())

        assertTrue(
            "no install was started",
            ApkFixtures.awaitUntil { shadowOf(application).peekNextStartedActivity() != null },
        )
        val started = shadowOf(application).peekNextStartedActivity()
        assertEquals(Intent.ACTION_VIEW, started.action)
        assertEquals("application/vnd.android.package-archive", started.type)
        verify(exactly = 0) { downloadManager.remove(any()) }
        // The installed bytes are the private copy, not the external file an attacker with
        // WRITE_EXTERNAL_STORAGE could swap between verification and the installer reading it.
        val staged = File(File(application.filesDir, "apk_updates"), apk.name)
        assertTrue("expected a private copy at $staged", staged.exists())
        assertEquals(bytes.toList(), staged.readBytes().toList())
        assertTrue(started.data.toString().contains("apk_updates"))
    }

    private fun completeIntent(): Intent =
        Intent(DownloadManager.ACTION_DOWNLOAD_COMPLETE)
            .putExtra(DownloadManager.EXTRA_DOWNLOAD_ID, downloadId)

    private fun successfulDownloadCursor(): MatrixCursor =
        MatrixCursor(
            arrayOf(
                DownloadManager.COLUMN_STATUS,
                DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR,
                DownloadManager.COLUMN_TOTAL_SIZE_BYTES,
            ),
        ).apply {
            addRow(arrayOf<Any>(DownloadManager.STATUS_SUCCESSFUL, 100L, 100L))
        }
}
