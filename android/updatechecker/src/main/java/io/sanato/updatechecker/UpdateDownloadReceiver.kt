package io.sanato.updatechecker

import android.app.DownloadManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.widget.Toast
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.io.File

internal class UpdateDownloadReceiver(
    private val info: UpdateInfo,
    private val downloadId: Long,
) : BroadcastReceiver() {
    override fun onReceive(
        context: Context,
        intent: Intent,
    ) {
        val completedId = intent.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1L)
        if (completedId != downloadId) return

        // Download IDs are a small, guessable, monotonically-increasing shared counter, not a
        // secret, and this receiver is RECEIVER_EXPORTED so any app on the device can send a
        // spoofed/premature DOWNLOAD_COMPLETE broadcast carrying the right ID. Re-confirm the
        // real status via DownloadManager itself before trusting the broadcast: if it's not
        // actually STATUS_SUCCESSFUL yet, keep listening instead of unregistering, so the genuine
        // completion broadcast (which will arrive later) is not missed.
        val downloadManager = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
        val isSuccessful =
            downloadManager.query(DownloadManager.Query().setFilterById(downloadId)).use { cursor ->
                cursor.moveToFirst() &&
                    cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)) ==
                    DownloadManager.STATUS_SUCCESSFUL
            }
        if (!isSuccessful) return

        // Best-effort: if the registration is already gone (the host went away, the process was
        // restarted) this throws IllegalArgumentException, and a download completing is not a
        // reason to crash the app.
        runCatching { context.unregisterReceiver(this) }

        // onReceive() is on the main thread and verifying means reading the whole APK twice
        // (manifest + SHA-256). goAsync() keeps the broadcast alive while that happens on a
        // worker: doing it inline is an ANR on a large package with slow storage.
        val pending = goAsync()
        verificationScope.launch {
            try {
                deliver(context, downloadManager)
            } catch (e: Exception) {
                // Nothing below may escape: an uncaught exception here kills the process, and the
                // only thing left to do is the same thing a rejection does.
                Log.w(TAG, "could not handle the finished update download", e)
                reject(context, downloadManager, ApkDownloader.downloadedFile(context, info))
            } finally {
                // null when onReceive() was invoked directly (a test) rather than dispatched.
                pending?.finish()
            }
        }
    }

    /** Runs on [Dispatchers.IO]. */
    private fun deliver(
        context: Context,
        downloadManager: DownloadManager,
    ) {
        val file = ApkDownloader.downloadedFile(context, info)
        val verdict = ApkVerifier.verify(context, file, info)
        if (verdict is ApkVerification.Rejected) {
            Log.w(TAG, "refusing the downloaded update: ${verdict.reason}")
            reject(context, downloadManager, file)
            return
        }

        VerifiedApkStore.remember(file, info)
        // Install from an app-private copy: on API <= 29 another app with WRITE_EXTERNAL_STORAGE
        // can replace the file in external storage between the check above and the installer
        // reading it. See ApkInstaller.
        val staged = ApkInstaller.stage(context, file)
        if (staged == null) {
            reject(context, downloadManager, file)
            return
        }
        val manager = context.applicationContext
        mainThread { ApkInstaller.launch(manager, staged) }
    }

    /**
     * The uniform failure path: the bytes go, the DownloadManager task goes (its row is what any
     * OS-level surface — notification, Downloads app — is attached to), and the user is told.
     */
    private fun reject(
        context: Context,
        downloadManager: DownloadManager,
        file: File,
    ) {
        file.delete()
        runCatching { downloadManager.remove(downloadId) }
        val appContext = context.applicationContext
        mainThread {
            Toast
                .makeText(
                    appContext,
                    appContext.getString(R.string.updatechecker_verify_failed),
                    Toast.LENGTH_LONG,
                ).show()
        }
    }

    private companion object {
        const val TAG = "UpdateChecker"

        /**
         * Process-lifetime, like `Dispatchers.IO` itself: a receiver cannot own a per-broadcast
         * scope it would never close, and `goAsync()` is what bounds the work's lifetime.
         */
        val verificationScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

        /**
         * Toasts and `startActivity` belong on the main thread. The `Handler` is created per call
         * rather than cached: a cached one binds to whichever `Looper` existed at class-load time.
         */
        fun mainThread(block: () -> Unit) {
            Handler(Looper.getMainLooper()).post(block)
        }
    }
}
