package io.sanato.updatechecker

import android.app.Activity
import android.app.AlertDialog
import android.app.Application
import android.app.DownloadManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.KeyEvent
import androidx.core.content.ContextCompat

internal object UpdateDialogPresenter {
    fun show(
        activity: Activity,
        info: UpdateInfo,
    ) {
        val builder =
            AlertDialog
                .Builder(activity)
                .setTitle(activity.getString(R.string.updatechecker_dialog_title, info.versionName))
                .setMessage(info.releaseNotes)
                .setCancelable(!info.force)
                .setPositiveButton(R.string.updatechecker_update_now) { _, _ ->
                    startDownload(activity, info)
                }

        if (!info.force) {
            builder.setNegativeButton(R.string.updatechecker_remind_later, null)
            builder.setNeutralButton(R.string.updatechecker_skip_version) { _, _ ->
                UpdateCheckPrefs.skipVersion(activity, info.versionCode)
            }
        }

        val dialog = builder.create()
        if (info.force) {
            dialog.setOnKeyListener { _, keyCode, _ -> keyCode == KeyEvent.KEYCODE_BACK }
        }
        dialog.show()
    }

    private fun startDownload(
        activity: Activity,
        info: UpdateInfo,
    ) {
        if (!needsInstallPermission(activity)) {
            enqueueDownload(activity, info)
            return
        }

        // The dialog the positive button just dismissed must come back when the user returns —
        // otherwise "update now" dismisses a *forced* update dialog, opens the settings page, and
        // the update is gone: one tap bypasses the whole flow. On return, continue where the
        // user left off: still no permission → ask again; granted → download.
        val onReturn =
            ResumeOnce(activity) { resumed ->
                if (needsInstallPermission(resumed)) show(resumed, info) else enqueueDownload(resumed, info)
            }
        activity.application.registerActivityLifecycleCallbacks(onReturn)
        try {
            val uri = Uri.parse("package:${activity.packageName}")
            activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, uri))
        } catch (e: ActivityNotFoundException) {
            // A device whose settings app does not handle the action used to crash the host here.
            // There is no detour to wait for, so put the dialog back instead of losing the update.
            onReturn.cancel()
            show(activity, info)
        }
    }

    /**
     * `true` from Android 8 onward while the user has not allowed this app to install packages.
     * Below 8 the permission does not exist and the installer prompt is the only gate there is.
     */
    private fun needsInstallPermission(activity: Activity): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !activity.packageManager.canRequestPackageInstalls()

    private fun enqueueDownload(
        activity: Activity,
        info: UpdateInfo,
    ) {
        val downloadId = ApkDownloader.enqueue(activity, info)
        registerDownloadReceiver(activity, UpdateDownloadReceiver(info, downloadId))
    }

    private fun registerDownloadReceiver(
        activity: Activity,
        receiver: UpdateDownloadReceiver,
    ) {
        val filter = IntentFilter(DownloadManager.ACTION_DOWNLOAD_COMPLETE)
        // DownloadManager's completion broadcast comes from a different UID (com.android.providers.downloads),
        // so RECEIVER_EXPORTED is required on API 33+ for it to reach us at all. Safe because
        // UpdateDownloadReceiver re-confirms real completion via DownloadManager.query() (not just broadcast
        // arrival) before unregistering, and the info/file checked always come from our own trusted config
        // fetch, never from the incoming Intent — a spoofed broadcast cannot install an attacker-controlled apk.
        //
        // ContextCompat.registerReceiver (not a manual SDK_INT branch) handles the flag requirement
        // uniformly across API levels — this also satisfies Android lint's
        // UnspecifiedRegisterReceiverFlag check, which flags any call to the unflagged 2-arg
        // registerReceiver overload regardless of which runtime branch it's guarded behind.
        ContextCompat.registerReceiver(activity, receiver, filter, ContextCompat.RECEIVER_EXPORTED)
    }

    /**
     * Runs [onReturned] exactly once, on the next resume of the activity that launched the
     * settings detour, then unregisters itself. Dropped if that activity is destroyed first.
     */
    private class ResumeOnce(
        private val activity: Activity,
        private val onReturned: (Activity) -> Unit,
    ) : Application.ActivityLifecycleCallbacks {
        private var finished = false

        override fun onActivityResumed(resumed: Activity) {
            if (finished || resumed !== activity) return
            finished = true
            cancel()
            onReturned(resumed)
        }

        override fun onActivityDestroyed(destroyed: Activity) {
            if (destroyed === activity) cancel()
        }

        fun cancel() {
            finished = true
            activity.application.unregisterActivityLifecycleCallbacks(this)
        }

        override fun onActivityCreated(
            activity: Activity,
            savedInstanceState: Bundle?,
        ) = Unit

        override fun onActivityStarted(activity: Activity) = Unit

        override fun onActivityPaused(activity: Activity) = Unit

        override fun onActivityStopped(activity: Activity) = Unit

        override fun onActivitySaveInstanceState(
            activity: Activity,
            outState: Bundle,
        ) = Unit
    }
}
