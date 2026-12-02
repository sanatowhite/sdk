package io.sanato.appkit.permissionkit

import android.app.Activity
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings

/**
 * The Android implementation of [PermissionGateway]: reads grants straight from the platform and
 * delegates every decision-shaped question to [AndroidPermissionRules].
 *
 * Nothing here decides anything — that is deliberate, and it is why this class carries no test of
 * its own beyond the pure rules: the parts that are easy to get wrong were pulled out into
 * [AndroidPermissionRules] precisely so they could be unit-tested on the JVM.
 *
 * ## What the host must supply
 *
 * - [context]: **an `Activity`** (or a wrapper around one). `shouldShowRequestPermissionRationale`
 *   is an `Activity` API, so with any other `Context` a denial can only be read as
 *   [PermissionStatus.DeniedPermanently], and [PermissionCoordinator] will jump to the settings
 *   screen instead of asking.
 * - [requester]: the function that actually shows the OS dialog. In Compose this is
 *   [LauncherPermissionRequester] around a `rememberLauncherForActivityResult(...)` launcher; see
 *   this module's `README.md` for the four-line wiring.
 * - [sdkInt]: overridable for tests. Production always uses the default.
 *
 * ## No manifest permissions of its own
 *
 * The host declares `CAMERA` / `RECORD_AUDIO` / `READ_MEDIA_IMAGES` + `READ_MEDIA_VISUAL_USER_SELECTED`
 * / `POST_NOTIFICATIONS` as it uses them. A permission that is not declared comes back as denied
 * from the OS, which surfaces as [PermissionOutcome.Denied] — not a crash.
 */
class AndroidPermissionGateway(
    private val context: Context,
    private val requester: PermissionRequester,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
) : PermissionGateway {
    private val activity: Activity? = context as? Activity

    override fun status(kind: PermissionKind): PermissionStatus =
        AndroidPermissionRules.statusFromGrants(
            kind = kind,
            sdkInt = sdkInt,
            isGranted = ::isGranted,
            notificationsAllowed = notificationsAllowed(),
        )

    override fun canAskAgain(kind: PermissionKind): Boolean {
        if (kind == PermissionKind.Tracking) return false
        if (kind == PermissionKind.Notifications && sdkInt < PermissionKind.Notifications.minApiLevel) {
            // No runtime permission below API 33; only the system settings screen can change it.
            return false
        }
        val permission = kind.manifestPermissionFor(sdkInt) ?: return false
        if (isGranted(permission)) return true
        if (kind == PermissionKind.Photos) {
            val partial = kind.partialAccessPermissionFor(sdkInt)
            // Partial access can still be upgraded to full access; that is not a denial.
            if (partial != null && isGranted(partial)) return true
        }
        return activity?.shouldShowRequestPermissionRationale(permission) ?: false
    }

    override suspend fun request(kind: PermissionKind): PermissionStatus {
        val permissions = kind.permissionsFor(sdkInt)
        // Nothing to ask (Tracking, notifications below API 33): report the current state instead of
        // launching an empty dialog, which on some OEMs dismisses immediately and looks like a denial.
        if (permissions.isEmpty()) return status(kind)
        val results = requester.request(permissions)
        return AndroidPermissionRules.statusAfterRequest(
            kind = kind,
            sdkInt = sdkInt,
            results = results,
            canAskAgain = canAskAgain(kind),
            notificationsAllowed = notificationsAllowed(),
        )
    }

    override suspend fun openSettings(): Boolean =
        try {
            val intent =
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.fromParts("package", context.packageName, null)
                    // An Activity context must not start a new task; anything else must.
                    if (activity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            context.startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        }

    private fun isGranted(permission: String): Boolean =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    /**
     * Below API 33 there is no `POST_NOTIFICATIONS`, so "notifications on" is a user setting rather
     * than a permission. `areNotificationsEnabled()` is API 24+, i.e. always available at this
     * module's minSdk; `true` if the service is somehow missing is the conservative default (the
     * host learns the real state when it posts).
     */
    private fun notificationsAllowed(): Boolean =
        context.getSystemService(NotificationManager::class.java)?.areNotificationsEnabled() ?: true
}
