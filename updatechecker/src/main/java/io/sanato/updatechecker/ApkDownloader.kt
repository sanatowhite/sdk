package io.sanato.updatechecker

import android.app.DownloadManager
import android.content.Context
import android.net.Uri
import java.io.File

internal object ApkDownloader {
    @Suppress("DEPRECATION") // setVisibleInDownloadsUi is deprecated, still honoured, and still
    // the difference between "reachable from the Downloads app" and not.
    fun enqueue(
        context: Context,
        info: UpdateInfo,
    ): Long {
        val downloadManager = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
        // The destination is deterministic (`update-<versionCode>.apk`), and DownloadManager
        // refuses to start a task whose destination file already exists: it fails the task
        // immediately and permanently with ERROR_FILE_ALREADY_EXISTS (1009), on every retry.
        // Nothing used to clear a stale target, and UpdateDownloader.download() enqueues on
        // every collection — so the ordinary "download finished, user cancelled the installer
        // or the install failed, they check for updates again" path was an unrecoverable
        // failure of the same versionCode. Remove the leftover first (DownloadManager writes
        // in place at this path, so a partially-downloaded file is the same file); the bytes
        // of a previous attempt are never trusted anyway — the verification runs on the fresh
        // result only. Best-effort: if the delete itself fails there is nothing better to do
        // than let the enqueue attempt report the real status.
        downloadedFile(context, info).delete()
        val request =
            DownloadManager
                .Request(Uri.parse(info.apkUrl))
                .setTitle(context.getString(R.string.updatechecker_download_title, info.versionName))
                // VISIBILITY_HIDDEN, not VISIBILITY_VISIBLE_NOTIFY_COMPLETED: the notification
                // mode is the only one that posts a *system* "download complete" notification
                // when the transfer finishes, and tapping it opens the system installer on the
                // downloaded file — which is a complete bypass of the package/signature check in
                // ApkVerifier (an attacker who can rewrite the update document can point apkUrl
                // at their own bytes; this SDK says "verification failed", the notification says
                // "tap to install"). The "you can install now" signal belongs to the host's UI,
                // after UpdateDownloadState.ReadyToInstall.
                .setNotificationVisibility(DownloadManager.Request.VISIBILITY_HIDDEN)
                // Same reasoning for the Downloads app entry (`setVisibleInDownloadsUi` defaults
                // to true): it is a second place the unfinished/unverified file can be opened.
                .setVisibleInDownloadsUi(false)
                .setDestinationInExternalFilesDir(context, "apk_updates", targetFileName(info))
                .setAllowedOverMetered(true)

        return downloadManager.enqueue(request)
    }

    fun targetFileName(info: UpdateInfo): String = "update-${info.versionCode}.apk"

    fun downloadedFile(
        context: Context,
        info: UpdateInfo,
    ): File = File(context.getExternalFilesDir("apk_updates"), targetFileName(info))
}
