package io.sanato.updatechecker

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.content.pm.SigningInfo
import android.os.Looper
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowSigningInfo
import java.io.File
import java.security.MessageDigest

/**
 * Fixtures for the APK-verification tests.
 *
 * Robolectric's `ShadowPackageManager` can hand the *real* `PackageManager` a fabricated
 * archive/installed `PackageInfo` (including a `SigningInfo` built through `ShadowSigningInfo`),
 * so the production code under test calls the real framework API. That is why this module needs
 * no test-only seam for "what does this APK claim to be" — the only thing a JVM test cannot
 * fabricate is a genuinely signed APK file, and the verifier never parses the file itself.
 */
internal object ApkFixtures {
    fun cert(label: String): Signature = Signature(label.toByteArray())

    fun signingInfo(
        signers: Array<Signature>,
        history: Array<Signature>? = null,
    ): SigningInfo =
        SigningInfo().also { info ->
            Shadow.extract<ShadowSigningInfo>(info).apply {
                setSignatures(signers)
                if (history != null) setPastSigningCertificates(history)
            }
        }

    /**
     * What `PackageManager.getPackageInfo(context.packageName, …)` will report for "us".
     *
     * `ShadowPackageManager.installPackage()` replaces the whole `PackageInfo`, which also drops
     * the manifest-derived `<provider>` declarations — and `FileProvider` resolves its paths
     * through `resolveContentProvider()`. The declared providers are carried over so a test can
     * both install a fake identity and reach the installer.
     */
    fun installApp(
        context: Context,
        versionCode: Long,
        signers: Array<Signature>,
        history: Array<Signature>? = null,
    ) {
        val declaredProviders =
            runCatching {
                context.packageManager.resolveContentProvider(
                    "${context.packageName}.versioncheck.fileprovider",
                    PackageManager.GET_META_DATA,
                )
            }.getOrNull()?.let { arrayOf(it) }
        shadowOf(context.packageManager).installPackage(
            PackageInfo().apply {
                packageName = context.packageName
                setLongVersionCode(versionCode)
                signingInfo = signingInfo(signers, history)
                providers = declaredProviders
            },
        )
    }

    /** What `PackageManager.getPackageArchiveInfo(path, …)` will report for [apk]. */
    fun archive(
        context: Context,
        apk: File,
        versionCode: Long,
        signers: Array<Signature>,
        packageName: String = context.packageName,
        history: Array<Signature>? = null,
    ) {
        shadowOf(context.packageManager).setPackageArchiveInfo(
            apk.absolutePath,
            PackageInfo().apply {
                this.packageName = packageName
                setLongVersionCode(versionCode)
                signingInfo = signingInfo(signers, history)
            },
        )
    }

    fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    fun updateInfo(
        versionCode: Long,
        sha256: String,
        force: Boolean = false,
    ) = UpdateInfo(
        versionCode = versionCode,
        versionName = "1.1.0",
        apkUrl = "https://example.com/app.apk",
        sha256 = sha256,
        releaseNotes = "",
        force = force,
    )

    /** The file `DownloadManager` would have left at the deterministic destination. */
    fun writeDownloadedApk(
        context: Context,
        info: UpdateInfo,
        bytes: ByteArray = "the bytes of an apk".toByteArray(),
    ): File =
        ApkDownloader.downloadedFile(context, info).apply {
            parentFile?.mkdirs()
            writeBytes(bytes)
        }

    /**
     * androidx `FileProvider` memoises one `PathStrategy` per authority in a static map, and that
     * map survives between Robolectric tests (the class is not per-test), while every test gets a
     * fresh temp `filesDir`. A strategy cached by an earlier test then points at roots that no
     * longer exist and `getUriForFile` fails with "Failed to find configured root" — a test-harness
     * artefact, never a production one. Cleared explicitly so each test resolves its own paths.
     */
    fun resetFileProviderCache() {
        val cache = Class.forName("androidx.core.content.FileProvider").getDeclaredField("sCache")
        cache.isAccessible = true
        (cache.get(null) as MutableMap<*, *>).clear()
    }

    /**
     * Waits for work that deliberately left the calling thread (verification, installer launch).
     * Drains the main looper on every turn because those paths hand their UI step back to it.
     */
    fun awaitUntil(
        timeoutMillis: Long = 5_000,
        condition: () -> Boolean,
    ): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMillis
        while (System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            if (condition()) return true
            Thread.sleep(10)
        }
        shadowOf(Looper.getMainLooper()).idle()
        return condition()
    }
}
