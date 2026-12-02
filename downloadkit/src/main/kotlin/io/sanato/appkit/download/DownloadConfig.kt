package io.sanato.appkit.download

import android.content.Context
import android.os.Environment
import java.io.File

/**
 * [downloadDir] is a plain [File], not derived from a [Context] at construction
 * time — keeps this type constructible in a pure-JVM unit test without
 * Robolectric. Use [DownloadConfig.default] for the module's default directory.
 *
 * ### Why the default is internal storage
 *
 * [default] puts both the `.part` bytes and the `<id>.meta` sidecars in
 * `context.filesDir`. The sidecar carries the request's headers, which for a
 * private resource means `Authorization`/`Cookie`, and app-private external
 * storage (`/sdcard/Android/data/<pkg>/…`) is **readable by any app holding
 * `READ_EXTERNAL_STORAGE`** on API 24–28 — this module's minSdk — so a bearer
 * token written there is a token handed to every other app on the device.
 *
 * A host may still point [downloadDir] at external storage explicitly (a large
 * media cache on a swappable SD card). When it does,
 * [isOnExternalStorage] reports it and the task store stops persisting
 * credential headers; see `store/TaskStore.kt` for exactly what that costs
 * (a credentialed download cannot be resumed across a process restart).
 */
data class DownloadConfig(
    val downloadDir: File,
    val maxConcurrent: Int = 3,
    val retryPolicy: DownloadRetryPolicy = DownloadRetryPolicy(),
    /**
     * Master switch for the foreground-service + notification path. `false`
     * means [Downloader] only ever runs the in-process queue (see
     * `queue/DownloadQueue.kt`) — no [android.app.Service], no
     * [android.app.Notification]. A consumer that wants silent background
     * transfers without a persistent notification sets this to `false` and
     * accepts that the OS may kill the process once it's backgrounded.
     */
    val notificationsEnabled: Boolean = true,
) {
    init {
        require(maxConcurrent >= 1) { "maxConcurrent must be >= 1, was $maxConcurrent" }
    }

    companion object {
        private const val DOWNLOAD_SUBDIR = "downloadkit"

        /** `filesDir/downloadkit` — internal storage, never the shared/external copy. See this class's KDoc. */
        fun default(context: Context): DownloadConfig =
            DownloadConfig(
                downloadDir = File(context.filesDir, DOWNLOAD_SUBDIR),
            )

        /**
         * Whether [dir] is somewhere other apps can read (app-specific external
         * storage, or anywhere on the legacy shared volume), i.e. whether
         * persisting a credential header into it would leak it.
         *
         * Checked against the app's own external roots plus the legacy shared
         * storage volume — a path this does not recognise is treated as
         * internal. That is the one wrong answer with a security consequence, so
         * it is worth naming: a host that writes downloads to a path outside
         * `context.getExternalFilesDirs`/`getExternalCacheDirs` **and** outside
         * `/sdcard`, `/mnt/sdcard` or `/storage/` (a vendor mount, a symlink)
         * must not rely on this returning `true`.
         */
        fun isOnExternalStorage(
            context: Context,
            dir: File,
        ): Boolean {
            val target = dir.absolutePath.normalizePath()
            val roots =
                buildList {
                    context.getExternalFilesDirs(null).filterNotNull().forEach(::add)
                    context.getExternalCacheDirs().filterNotNull().forEach(::add)
                    @Suppress("DEPRECATION")
                    Environment.getExternalStorageDirectory()?.let(::add)
                }
            if (roots.any { root -> target.isAtOrUnder(root.absolutePath.normalizePath()) }) return true
            return LEGACY_SHARED_STORAGE_PREFIXES.any { target.isAtOrUnder(it) }
        }

        /** Volume prefixes shared-storage paths have shipped under; a superset is fine, a subset is not. */
        private val LEGACY_SHARED_STORAGE_PREFIXES = listOf("/sdcard", "/mnt/sdcard", "/storage")

        private fun String.normalizePath(): String = trimEnd('/')

        private fun String.isAtOrUnder(root: String): Boolean = this == root || startsWith("$root/")
    }
}
