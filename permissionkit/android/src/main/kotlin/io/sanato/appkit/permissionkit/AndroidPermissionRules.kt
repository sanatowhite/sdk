package io.sanato.appkit.permissionkit

import android.Manifest
import android.os.Build

/**
 * The Android-specific status rules, kept as pure functions so they can be unit-tested on the JVM.
 *
 * [AndroidPermissionGateway] does nothing but read the platform and call into here; anything that
 * can be answered from inputs alone lives in this file. That split is what lets the interesting
 * Android cases (API 33 notification permission, API 34 partial media access, "there is no
 * permission string here") be table-tested without Robolectric or a device.
 */
internal object AndroidPermissionRules {
    /**
     * Status read from *current* grants.
     *
     * @param isGranted per-permission grant check (`checkSelfPermission(...) == GRANTED`).
     * @param notificationsAllowed result of `NotificationManager.areNotificationsEnabled()`; only
     *   read below API 33, where there is no runtime permission and system settings is the only
     *   switch.
     */
    fun statusFromGrants(
        kind: PermissionKind,
        sdkInt: Int,
        isGranted: (String) -> Boolean,
        notificationsAllowed: Boolean,
    ): PermissionStatus {
        // Tracking has no Android counterpart at any level: one row, one answer.
        if (kind == PermissionKind.Tracking) return PermissionStatus.Unsupported
        if (kind == PermissionKind.Notifications && sdkInt < PermissionKind.Notifications.minApiLevel) {
            // Below API 33 nothing is asked and nothing can be asked: the OS allows notifications
            // unless the user turned them off in settings, so that setting *is* the status. This
            // reads as Granted/Denied rather than Unsupported on purpose — `Unsupported` is what
            // the iOS mirror never reports for this kind, and reporting it here would make a
            // notification feature vanish on Android 7-12.
            return if (notificationsAllowed) PermissionStatus.Granted else PermissionStatus.Denied
        }
        if (kind == PermissionKind.Photos && sdkInt >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val partial = kind.partialAccessPermissionFor(sdkInt)
            val full = kind.manifestPermissionFor(sdkInt)
            if (full != null && partial != null && !isGranted(full) && isGranted(partial)) {
                return PermissionStatus.Limited
            }
        }
        val permission = kind.manifestPermissionFor(sdkInt) ?: return PermissionStatus.Unsupported
        return if (isGranted(permission)) PermissionStatus.Granted else PermissionStatus.Denied
    }

    /**
     * Status after the user answered a request, i.e. mapped from the
     * `ActivityResultContracts.RequestMultiplePermissions` result map plus whether the OS will
     * still ask.
     *
     * A permission missing from [results] counts as denied: some OEMs drop permissions the host did
     * not declare instead of reporting them.
     *
     * A denial is [PermissionStatus.Denied] or [PermissionStatus.DeniedPermanently] depending on
     * [canAskAgain] *after* the dialog closed — that is where the Android "Don't ask again" answer
     * shows up, and it is the reason `status()` alone cannot express it.
     */
    fun statusAfterRequest(
        kind: PermissionKind,
        sdkInt: Int,
        results: Map<String, Boolean>,
        canAskAgain: Boolean,
        notificationsAllowed: Boolean,
    ): PermissionStatus {
        if (kind == PermissionKind.Tracking) return PermissionStatus.Unsupported
        if (kind == PermissionKind.Notifications && sdkInt < PermissionKind.Notifications.minApiLevel) {
            return if (notificationsAllowed) PermissionStatus.Granted else PermissionStatus.Denied
        }
        if (kind == PermissionKind.Photos && sdkInt >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val partial = kind.partialAccessPermissionFor(sdkInt)
            if (results[Manifest.permission.READ_MEDIA_IMAGES] == true) return PermissionStatus.Granted
            if (partial != null && results[partial] == true) return PermissionStatus.Limited
        } else {
            val permission = kind.manifestPermissionFor(sdkInt) ?: return PermissionStatus.Unsupported
            if (results[permission] == true) return PermissionStatus.Granted
        }
        return if (canAskAgain) PermissionStatus.Denied else PermissionStatus.DeniedPermanently
    }
}
