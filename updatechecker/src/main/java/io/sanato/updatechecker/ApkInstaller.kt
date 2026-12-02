package io.sanato.updatechecker

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.core.content.FileProvider
import java.io.File

/**
 * Turns "bytes that passed [ApkVerifier]" into an installer that is already running, without
 * leaving a window in which somebody else can change what gets installed.
 *
 * The verified file lives in `getExternalFilesDir("apk_updates")` under a predictable name
 * (`update-<versionCode>.apk`). On API <= 29 an app holding `WRITE_EXTERNAL_STORAGE` can replace
 * it between the check and the moment the package installer opens it, so the installer is never
 * pointed at that file: the bytes are copied into app-private storage (`filesDir`, unreadable and
 * unwritable from other apps) and the copy is what goes into the `content://` URI.
 */
internal object ApkInstaller {
    private const val TAG = "UpdateChecker"
    private const val DIRECTORY = "apk_updates"

    /**
     * Copies [verified] into private storage, keeping the file name so the URI stays stable.
     * Returns `null` when the copy could not be made — installing the original instead would
     * throw the whole point away.
     */
    fun stage(
        context: Context,
        verified: File,
    ): File? =
        try {
            val directory = File(context.filesDir, DIRECTORY).apply { mkdirs() }
            val staged = File(directory, verified.name)
            verified.inputStream().use { input ->
                staged.outputStream().use { output -> input.copyTo(output) }
            }
            staged
        } catch (e: Exception) {
            Log.w(TAG, "could not stage the verified apk for installation", e)
            null
        }

    /**
     * Hands [staged] to the system installer. Returns `false` when no installer accepted it — the
     * host may then say so; it must not crash, because a device without a package installer
     * activity is a device, not a bug in the caller.
     */
    fun launch(
        context: Context,
        staged: File,
    ): Boolean {
        val apkUri =
            try {
                // SDK-owned authority, never the host's: these are two different <provider>
                // declarations, and using the wrong one throws IllegalArgumentException.
                FileProvider.getUriForFile(
                    context,
                    "${context.packageName}.versioncheck.fileprovider",
                    staged,
                )
            } catch (e: IllegalArgumentException) {
                Log.w(TAG, "could not expose the verified apk to the installer", e)
                return false
            }
        val installIntent =
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(apkUri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        return try {
            context.startActivity(installIntent)
            true
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "no package installer accepted the update", e)
            false
        }
    }
}

/**
 * What this SDK verified, so [UpdateDownloader.install] can re-run the comparison instead of
 * trusting a path.
 *
 * The public `install(file)` signature carries no `UpdateInfo` (it cannot: that signature is
 * frozen), so the expectation has to be remembered when the bytes pass verification. Keyed by
 * absolute path; the destination name embeds the version code, so a re-download of the same
 * version replaces its own entry and two different versions never collide.
 */
internal object VerifiedApkStore {
    private val expectations = mutableMapOf<String, UpdateInfo>()

    @Synchronized
    fun remember(
        file: File,
        info: UpdateInfo,
    ) {
        expectations[file.absolutePath] = info
    }

    @Synchronized
    fun expectationFor(file: File): UpdateInfo? = expectations[file.absolutePath]

    @Synchronized
    fun forget(file: File) {
        expectations.remove(file.absolutePath)
    }
}
