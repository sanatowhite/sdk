package io.sanato.updatechecker

import android.app.Application
import android.app.DownloadManager
import android.content.Context
import android.content.ContextWrapper
import android.database.MatrixCursor
import androidx.test.core.app.ApplicationProvider
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkObject
import io.mockk.unmockkAll
import io.mockk.verify
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.After
import org.junit.Before
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference

/**
 * `DownloadManager` is replaced with a mock here on purpose: Robolectric's own
 * `ShadowDownloadManager` always answers a query for an id it recorded on
 * `enqueue`, so it cannot express "the row is gone" — the exact case these
 * tests are about.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdateDownloaderTest {
    private val base: Application = ApplicationProvider.getApplicationContext()

    @Before
    fun setUp() {
        ApkFixtures.resetFileProviderCache()
    }

    @After
    fun tearDown() {
        unmockkAll()
    }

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


    /**
     * Regression: the flow used to hand the caller a `ReadyToInstall` file after checking only
     * the digest from the same document that carried the URL. A failing identity/signature/
     * version check is a rejection, and the bytes have to go — plus the DownloadManager task,
     * because its row is what the system's "download complete" notification is attached to.
     */
    @Test
    fun `a download whose verification fails is deleted and the download removed`() =
        runTest {
            val bytes = "the bytes of an apk".toByteArray()
            val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = ApkFixtures.sha256(bytes))
            val apk = ApkDownloader.downloadedFile(base, info)
            ApkFixtures.installApp(base, versionCode = 7, signers = arrayOf(ApkFixtures.cert("release")))
            ApkFixtures.archive(base, apk, versionCode = 8, signers = arrayOf(ApkFixtures.cert("release")))
            // Same bytes, but the config announces a digest that does not match them.
            val tampered = info.copy(sha256 = "0".repeat(64))
            val downloadManager = downloadManagerProducing(apk, bytes)

            val states = UpdateDownloader(contextWith(downloadManager)).download(tampered).toList()

            assertTrue("expected Failed, got ${states.last()}", states.last() is UpdateDownloadState.Failed)
            assertFalse("the rejected bytes must be deleted", apk.exists())
            verify { downloadManager.remove(42L) }
        }

    /**
     * Regression: `download()` verifies a whole file, and every caller collects it from a
     * main-thread scope (`:feature-update` uses `viewModelScope`). Hashing an APK there is an
     * ANR on slow storage; verification has to leave the collecting thread.
     */
    @Test
    fun `verification does not run on the collecting thread`() =
        runTest {
            val bytes = "the bytes of an apk".toByteArray()
            val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = ApkFixtures.sha256(bytes))
            val apk = ApkDownloader.downloadedFile(base, info)
            ApkFixtures.installApp(base, versionCode = 7, signers = arrayOf(ApkFixtures.cert("release")))
            ApkFixtures.archive(base, apk, versionCode = 8, signers = arrayOf(ApkFixtures.cert("release")))
            val downloadManager = downloadManagerProducing(apk, bytes)
            val verifyingThread = AtomicReference<Thread>()
            mockkObject(Sha256Verifier)
            every { Sha256Verifier.matches(any(), any()) } answers {
                verifyingThread.set(Thread.currentThread())
                true
            }
            val collector = Executors.newSingleThreadExecutor { Thread(it, "collector") }.asCoroutineDispatcher()
            try {
                val states =
                    withContext(collector) {
                        withTimeoutOrNull(10_000) {
                            UpdateDownloader(contextWith(downloadManager)).download(info).toList()
                        }
                    }

                assertNotNull(states)
                assertTrue(
                    "expected ReadyToInstall, got ${states!!.last()}",
                    states.last() is UpdateDownloadState.ReadyToInstall,
                )
                assertNotEquals(
                    "SHA-256 must not run on the thread that collects the flow",
                    "collector",
                    verifyingThread.get()?.name,
                )
            } finally {
                collector.close()
            }
        }

    /**
     * Regression (TOCTOU): the download lands in external storage under a predictable name, so
     * on API <= 29 another app holding WRITE_EXTERNAL_STORAGE can replace it between the
     * "verified" state and the moment the user taps install. `install()` therefore re-runs the
     * comparison against what it verified, and installs a copy the other app cannot write.
     */
    @Test
    fun `install refuses a file whose bytes changed after verification`() {
        val originalBytes = "the bytes of an apk".toByteArray()
        val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = ApkFixtures.sha256(originalBytes))
        val apk = ApkFixtures.writeDownloadedApk(base, info, originalBytes)
        ApkFixtures.installApp(base, versionCode = 7, signers = arrayOf(ApkFixtures.cert("release")))
        ApkFixtures.archive(base, apk, versionCode = 8, signers = arrayOf(ApkFixtures.cert("release")))
        VerifiedApkStore.remember(apk, info)
        // Same path, same (shadow-registered) manifest, different bytes.
        apk.writeBytes("bytes swapped by another app".toByteArray())

        UpdateDownloader(base).install(apk)

        assertTrue("the swapped bytes must be deleted", ApkFixtures.awaitUntil { !apk.exists() })
        assertNull("nothing may be installed", shadowOf(base).peekNextStartedActivity())
    }

    /** `install()` re-checks identity even for a file this SDK never verified itself. */
    @Test
    fun `install refuses an unverified file that is signed by someone else`() {
        val bytes = "the bytes of an apk".toByteArray()
        val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = ApkFixtures.sha256(bytes))
        val apk = ApkFixtures.writeDownloadedApk(base, info, bytes)
        ApkFixtures.installApp(base, versionCode = 7, signers = arrayOf(ApkFixtures.cert("release")))
        ApkFixtures.archive(base, apk, versionCode = 8, signers = arrayOf(ApkFixtures.cert("attacker")))

        UpdateDownloader(base).install(apk)

        assertTrue(ApkFixtures.awaitUntil { !apk.exists() })
        assertNull(shadowOf(base).peekNextStartedActivity())
    }

    /** The happy path: a file that still matches is installed. */
    @Test
    fun `install installs a file that still matches what was verified`() {
        val bytes = "the bytes of an apk".toByteArray()
        val info = ApkFixtures.updateInfo(versionCode = 8, sha256 = ApkFixtures.sha256(bytes))
        val apk = ApkFixtures.writeDownloadedApk(base, info, bytes)
        ApkFixtures.installApp(base, versionCode = 7, signers = arrayOf(ApkFixtures.cert("release")))
        ApkFixtures.archive(base, apk, versionCode = 8, signers = arrayOf(ApkFixtures.cert("release")))
        VerifiedApkStore.remember(apk, info)

        UpdateDownloader(base).install(apk)

        assertTrue(
            "no install was started",
            ApkFixtures.awaitUntil { shadowOf(base).peekNextStartedActivity() != null },
        )
        assertEquals(android.content.Intent.ACTION_VIEW, shadowOf(base).peekNextStartedActivity()?.action)
    }

    /**
     * A DownloadManager that behaves like the real one: `enqueue` clears the stale destination
     * (the production code does that too) and then the transfer writes the expected bytes there.
     * The bytes have to appear *after* enqueue — writing them before would be deleted as a
     * leftover of a previous attempt.
     */
    private fun downloadManagerProducing(
        apk: java.io.File,
        bytes: ByteArray,
    ): DownloadManager =
        mockk<DownloadManager>(relaxed = true).also { downloadManager ->
            every { downloadManager.enqueue(any()) } answers {
                apk.parentFile?.mkdirs()
                apk.writeBytes(bytes)
                42L
            }
            every { downloadManager.query(any()) } returns successfulCursor()
        }

    private fun successfulCursor(): MatrixCursor =
        MatrixCursor(
            arrayOf(
                DownloadManager.COLUMN_STATUS,
                DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR,
                DownloadManager.COLUMN_TOTAL_SIZE_BYTES,
            ),
        ).apply {
            addRow(arrayOf<Any>(DownloadManager.STATUS_SUCCESSFUL, 100L, 100L))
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
