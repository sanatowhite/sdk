package io.sanato.updatechecker

import android.app.DownloadManager
import android.content.Context
import android.net.Uri
import java.io.File

internal object ApkDownloader {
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
        // of a previous attempt are never trusted anyway — the SHA-256 check runs on the
        // fresh result only. Best-effort: if the delete itself fails there is nothing better
        // to do than let the enqueue attempt report the real status.
        downloadedFile(context, info).delete()
        val request =
            DownloadManager
                .Request(Uri.parse(info.apkUrl))
                .setTitle(context.getString(R.string.updatechecker_download_title, info.versionName))
                .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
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
