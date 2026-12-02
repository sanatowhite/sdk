package io.sanato.updatechecker

import android.content.Context
import android.content.pm.PackageInfo
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.IOException

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdateCheckerTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()

    private fun installCurrentVersion(versionCode: Long) {
        val packageInfo =
            PackageInfo().apply {
                packageName = context.packageName
                setLongVersionCode(versionCode)
            }
        shadowOf(context.packageManager).installPackage(packageInfo)
    }

    @Test
    fun `returns Available when remote version is newer`() =
        runTest {
            installCurrentVersion(6L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String) =
                        """
                        {
                          "versionCode": 7,
                          "versionName": "1.0.1",
                          "apkUrl": "https://example.com/app.apk",
                          "sha256": "abc",
                          "releaseNotes": "notes",
                          "force": false
                        }
                        """.trimIndent()
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            val result = checker.check()

            assertTrue(result is UpdateResult.Available)
            assertEquals(7L, (result as UpdateResult.Available).info.versionCode)
        }

    @Test
    fun `returns UpToDate when remote version is not newer`() =
        runTest {
            installCurrentVersion(7L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String) =
                        """{"versionCode": 7, "versionName": "1.0.1", "apkUrl": "https://example.com/app.apk", "sha256": "abc", "force": false}"""
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            val result = checker.check()

            assertEquals(UpdateResult.UpToDate, result)
        }

    @Test
    fun `returns Error when fetch throws`() =
        runTest {
            installCurrentVersion(6L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String): String = throw IOException("network down")
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            val result = checker.check()

            assertTrue(result is UpdateResult.Error)
        }

    @Test
    fun `returns UpToDate when the available version was skipped`() =
        runTest {
            installCurrentVersion(6L)
            UpdateCheckPrefs.skipVersion(context, 7L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String) =
                        """{"versionCode": 7, "versionName": "1.0.1", "apkUrl": "https://example.com/app.apk", "sha256": "abc", "force": false}"""
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            val result = checker.check()

            assertEquals(UpdateResult.UpToDate, result)
        }

    @Test
    fun `returns Available when a newer version supersedes a skipped one`() =
        runTest {
            installCurrentVersion(6L)
            UpdateCheckPrefs.skipVersion(context, 7L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String) =
                        """{"versionCode": 8, "versionName": "1.0.2", "apkUrl": "https://example.com/app.apk", "sha256": "abc", "force": false}"""
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            val result = checker.check()

            assertTrue(result is UpdateResult.Available)
            assertEquals(8L, (result as UpdateResult.Available).info.versionCode)
        }

    /**
     * Regression: neither `configUrl` nor `apkUrl` had a scheme constraint. Hiding the payload
     * behind TLS is not something a `DownloadManager`/`HttpURLConnection` redirect default should
     * be trusted to do, so plain `http` is refused with a reason instead of silently fetched.
     */
    @Test
    fun `refuses a non-https config url without fetching it`() =
        runTest {
            installCurrentVersion(6L)
            var fetched = false
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String): String {
                        fetched = true
                        return """{"versionCode": 7, "versionName": "1.0.1", "apkUrl": "https://example.com/app.apk", "sha256": "abc", "force": false}"""
                    }
                }
            val checker = UpdateChecker(context, "http://example.com/version.json", fetcher)

            val result = checker.check()

            assertTrue("expected Error, got $result", result is UpdateResult.Error)
            assertTrue(
                "the reason should name the requirement: ${(result as UpdateResult.Error).message}",
                result.message.contains("https"),
            )
            assertFalse("a rejected url must not be fetched", fetched)
        }

    @Test
    fun `refuses an update whose apk url is not https`() =
        runTest {
            installCurrentVersion(6L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String) =
                        """{"versionCode": 7, "versionName": "1.0.1", "apkUrl": "http://example.com/app.apk", "sha256": "abc", "force": false}"""
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            val result = checker.check()

            assertTrue("expected Error, got $result", result is UpdateResult.Error)
            assertTrue(
                "the reason should name the requirement: ${(result as UpdateResult.Error).message}",
                result.message.contains("https"),
            )
        }

    @Test
    fun `skipVersion on the instance persists via UpdateCheckPrefs`() =
        runTest {
            installCurrentVersion(6L)
            val fetcher = object : ConfigFetcher {
                override fun fetch(configUrl: String): String = throw IOException("unused")
            }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            checker.skipVersion(7L)

            assertEquals(7L, UpdateCheckPrefs.skippedVersionCode(context))
        }

    @Test
    fun `a failed check still spends the day's budget`() =
        runTest {
            installCurrentVersion(6L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String): String = throw IOException("network down")
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            val result = checker.check()

            // The attempt counts even though it failed: a dead endpoint must cost one request per
            // day, not one per launch. (A host that wants to retry sooner calls check() directly —
            // the throttle only gates the *automatic* path.)
            assertTrue(result is UpdateResult.Error)
            assertFalse(UpdateChecker.shouldAutoCheck(context))
        }

    @Test
    fun `a successful check spends the day's budget`() =
        runTest {
            installCurrentVersion(7L)
            val fetcher =
                object : ConfigFetcher {
                    override fun fetch(configUrl: String) =
                        """{"versionCode": 7, "versionName": "1.0.1", "apkUrl": "https://example.com/app.apk", "sha256": "abc", "force": false}"""
                }
            val checker = UpdateChecker(context, "https://example.com/version.json", fetcher)

            checker.check()

            assertFalse(UpdateChecker.shouldAutoCheck(context))
        }

    @Test
    fun `the host can spend the budget itself without running a check`() {
        // A host that performs its own request (custom fetcher, its own UI) still needs the
        // throttle to stay honest afterwards.
        assertTrue(UpdateChecker.shouldAutoCheck(context))

        UpdateChecker.markAutoChecked(context)

        assertFalse(UpdateChecker.shouldAutoCheck(context))
        assertEquals(
            "whichever day the module recorded, the public policy must read the same one",
            AutoCheckPolicy(context).lastAutoCheckDay,
            SharedPreferencesAutoCheckStore(context).lastAutoCheckDay,
        )
    }
}
