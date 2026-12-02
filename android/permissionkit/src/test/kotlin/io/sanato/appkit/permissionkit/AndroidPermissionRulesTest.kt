package io.sanato.appkit.permissionkit

import android.Manifest
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The pure Android status rules that [AndroidPermissionGateway] delegates to — the Android-only
 * edge cases that used to be re-derived (wrongly) at host call sites: no runtime notification
 * permission below API 33, partial media access on API 34, "there is no permission string here".
 */
class AndroidPermissionRulesTest {
    private val grantedNothing: (String) -> Boolean = { false }

    private fun statusAt(
        kind: PermissionKind,
        sdkInt: Int,
        grantedPermissions: Set<String> = emptySet(),
        notificationsAllowed: Boolean = true,
    ): PermissionStatus =
        AndroidPermissionRules.statusFromGrants(
            kind = kind,
            sdkInt = sdkInt,
            isGranted = { it in grantedPermissions },
            notificationsAllowed = notificationsAllowed,
        )

    // ── reading current grants ────────────────────────────────────────────────────────────────

    @Test
    fun trackingIsUnsupportedAtEveryLevel() {
        for (sdkInt in listOf(24, 32, 33, 34, 36)) {
            assertEquals(
                PermissionStatus.Unsupported,
                statusAt(PermissionKind.Tracking, sdkInt),
            )
        }
    }

    @Test
    fun notificationsBelowApi33ReadTheSystemSettingNotAPermission() {
        assertEquals(
            PermissionStatus.Granted,
            statusAt(PermissionKind.Notifications, 32, notificationsAllowed = true),
        )
        assertEquals(
            PermissionStatus.Denied,
            statusAt(PermissionKind.Notifications, 32, notificationsAllowed = false),
        )
        // ... and never Unsupported: notifications exist on Android 7-12.
        for (sdkInt in listOf(24, 26, 29, 32)) {
            assertEquals(
                PermissionStatus.Granted,
                statusAt(PermissionKind.Notifications, sdkInt, notificationsAllowed = true),
            )
        }
    }

    @Test
    fun notificationsFromApi33ReadTheRuntimePermission() {
        assertEquals(
            PermissionStatus.Denied,
            statusAt(PermissionKind.Notifications, 33, notificationsAllowed = true),
        )
        assertEquals(
            PermissionStatus.Granted,
            statusAt(
                PermissionKind.Notifications,
                33,
                setOf(Manifest.permission.POST_NOTIFICATIONS),
            ),
        )
    }

    @Test
    fun photosAreLimitedWhenOnlyPartialAccessIsGranted() {
        val partial = setOf(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
        assertEquals(PermissionStatus.Limited, statusAt(PermissionKind.Photos, 34, partial))
        assertEquals(PermissionStatus.Limited, statusAt(PermissionKind.Photos, 36, partial))
        // Full access wins over partial access.
        assertEquals(
            PermissionStatus.Granted,
            statusAt(
                PermissionKind.Photos,
                34,
                partial + Manifest.permission.READ_MEDIA_IMAGES,
            ),
        )
        assertEquals(PermissionStatus.Denied, statusAt(PermissionKind.Photos, 34, emptySet()))
    }

    @Test
    fun partialAccessPermissionIsIgnoredBelowApi34() {
        val partial = setOf(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
        assertEquals(PermissionStatus.Denied, statusAt(PermissionKind.Photos, 33, partial))
        assertEquals(
            PermissionStatus.Granted,
            statusAt(PermissionKind.Photos, 32, setOf(Manifest.permission.READ_EXTERNAL_STORAGE)),
        )
        assertEquals(
            PermissionStatus.Denied,
            statusAt(PermissionKind.Photos, 32, partial),
        )
    }

    @Test
    fun cameraAndMicrophoneReadTheirOwnPermission() {
        assertEquals(
            PermissionStatus.Granted,
            statusAt(PermissionKind.Camera, 36, setOf(Manifest.permission.CAMERA)),
        )
        assertEquals(
            PermissionStatus.Denied,
            statusAt(PermissionKind.Camera, 36, setOf(Manifest.permission.RECORD_AUDIO)),
        )
        assertEquals(
            PermissionStatus.Granted,
            statusAt(PermissionKind.Microphone, 36, setOf(Manifest.permission.RECORD_AUDIO)),
        )
        assertEquals(
            PermissionStatus.Denied,
            AndroidPermissionRules.statusFromGrants(
                PermissionKind.Microphone,
                36,
                grantedNothing,
                notificationsAllowed = true,
            ),
        )
    }

    // ── after the user answered a request ─────────────────────────────────────────────────────

    private fun afterRequest(
        kind: PermissionKind,
        sdkInt: Int,
        results: Map<String, Boolean>,
        canAskAgain: Boolean,
        notificationsAllowed: Boolean = true,
    ): PermissionStatus =
        AndroidPermissionRules.statusAfterRequest(
            kind = kind,
            sdkInt = sdkInt,
            results = results,
            canAskAgain = canAskAgain,
            notificationsAllowed = notificationsAllowed,
        )

    @Test
    fun grantedResultIsGranted() {
        assertEquals(
            PermissionStatus.Granted,
            afterRequest(PermissionKind.Camera, 36, mapOf(Manifest.permission.CAMERA to true), canAskAgain = false),
        )
    }

    @Test
    fun denialIsPermanentExactlyWhenTheOsWillNotAskAgain() {
        val denied = mapOf(Manifest.permission.CAMERA to false)
        assertEquals(
            PermissionStatus.Denied,
            afterRequest(PermissionKind.Camera, 36, denied, canAskAgain = true),
        )
        assertEquals(
            PermissionStatus.DeniedPermanently,
            afterRequest(PermissionKind.Camera, 36, denied, canAskAgain = false),
        )
    }

    @Test
    fun missingPermissionCountsAsDenied() {
        assertEquals(
            PermissionStatus.DeniedPermanently,
            afterRequest(PermissionKind.Camera, 36, emptyMap(), canAskAgain = false),
        )
        // A different permission granted is not this kind's grant.
        assertEquals(
            PermissionStatus.Denied,
            afterRequest(
                PermissionKind.Camera,
                36,
                mapOf(Manifest.permission.RECORD_AUDIO to true),
                canAskAgain = true,
            ),
        )
    }

    @Test
    fun partialMediaAnswerIsLimited() {
        assertEquals(
            PermissionStatus.Limited,
            afterRequest(
                PermissionKind.Photos,
                34,
                mapOf(
                    Manifest.permission.READ_MEDIA_IMAGES to false,
                    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED to true,
                ),
                canAskAgain = false,
            ),
        )
        assertEquals(
            PermissionStatus.Granted,
            afterRequest(
                PermissionKind.Photos,
                34,
                mapOf(
                    Manifest.permission.READ_MEDIA_IMAGES to true,
                    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED to true,
                ),
                canAskAgain = false,
            ),
        )
        // Below API 34 the partial permission cannot arrive from a real dialog; a stale entry must
        // not turn a denial into Limited.
        assertEquals(
            PermissionStatus.Denied,
            afterRequest(
                PermissionKind.Photos,
                33,
                mapOf(
                    Manifest.permission.READ_MEDIA_IMAGES to false,
                    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED to true,
                ),
                canAskAgain = true,
            ),
        )
    }

    @Test
    fun notificationsBelowApi33IgnoreTheResultMap() {
        assertEquals(
            PermissionStatus.Granted,
            afterRequest(
                PermissionKind.Notifications,
                32,
                emptyMap(),
                canAskAgain = false,
                notificationsAllowed = true,
            ),
        )
        assertEquals(
            PermissionStatus.Denied,
            afterRequest(
                PermissionKind.Notifications,
                32,
                mapOf(Manifest.permission.POST_NOTIFICATIONS to true),
                canAskAgain = false,
                notificationsAllowed = false,
            ),
        )
    }

    @Test
    fun trackingStaysUnsupportedAfterARequest() {
        assertEquals(
            PermissionStatus.Unsupported,
            afterRequest(PermissionKind.Tracking, 36, emptyMap(), canAskAgain = true),
        )
    }
}
