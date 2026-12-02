package io.sanato.appkit.permissionkit

import android.Manifest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * The API-level table behind [PermissionKind]: which permission string a kind means at each OS
 * level. This is the mapping every forked app inlined (and got wrong for API 33/34), so each
 * boundary gets its own assertion.
 */
class PermissionKindTest {
    private val latestApi = 36

    @Test
    fun notificationPermissionExistsOnlyFromApi33() {
        assertNull(PermissionKind.Notifications.manifestPermissionFor(32))
        assertNull(PermissionKind.Notifications.manifestPermissionFor(Api.MIN_API))
        assertEquals(
            Manifest.permission.POST_NOTIFICATIONS,
            PermissionKind.Notifications.manifestPermissionFor(33),
        )
        assertEquals(
            Manifest.permission.POST_NOTIFICATIONS,
            PermissionKind.Notifications.manifestPermissionFor(latestApi),
        )
        assertEquals(emptyList<String>(), PermissionKind.Notifications.permissionsFor(32))
        assertEquals(
            listOf(Manifest.permission.POST_NOTIFICATIONS),
            PermissionKind.Notifications.permissionsFor(33),
        )
    }

    @Test
    fun mediaPermissionSplitsAtApi33() {
        assertNull(PermissionKind.Photos.manifestPermissionFor(Api.BELOW_MIN_API))
        assertEquals(
            Manifest.permission.READ_EXTERNAL_STORAGE,
            PermissionKind.Photos.manifestPermissionFor(Api.MIN_API),
        )
        assertEquals(
            Manifest.permission.READ_EXTERNAL_STORAGE,
            PermissionKind.Photos.manifestPermissionFor(32),
        )
        assertEquals(Manifest.permission.READ_MEDIA_IMAGES, PermissionKind.Photos.manifestPermissionFor(33))
        assertEquals(Manifest.permission.READ_MEDIA_IMAGES, PermissionKind.Photos.manifestPermissionFor(34))
        assertEquals(Manifest.permission.READ_MEDIA_IMAGES, PermissionKind.Photos.manifestPermissionFor(latestApi))
    }

    @Test
    fun photosAlsoRequestThePartialAccessPermissionFromApi34() {
        assertNull(PermissionKind.Photos.partialAccessPermissionFor(33))
        assertEquals(
            Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
            PermissionKind.Photos.partialAccessPermissionFor(34),
        )
        assertEquals(
            listOf(Manifest.permission.READ_MEDIA_IMAGES),
            PermissionKind.Photos.permissionsFor(33),
        )
        assertEquals(
            listOf(
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
            ),
            PermissionKind.Photos.permissionsFor(34),
        )
        // Every other kind has no partial-access notion at any level.
        for (kind in PermissionKind.entries - PermissionKind.Photos) {
            assertNull("$kind has no partial access", kind.partialAccessPermissionFor(34))
            assertNull(kind.partialAccessPermissionFor(latestApi))
        }
    }

    @Test
    fun mediaPermissionTableIsComplete() {
        val expected =
            mapOf(
                Api.BELOW_MIN_API to null,
                Api.MIN_API to Manifest.permission.READ_EXTERNAL_STORAGE,
                29 to Manifest.permission.READ_EXTERNAL_STORAGE,
                32 to Manifest.permission.READ_EXTERNAL_STORAGE,
                33 to Manifest.permission.READ_MEDIA_IMAGES,
                34 to Manifest.permission.READ_MEDIA_IMAGES,
                35 to Manifest.permission.READ_MEDIA_IMAGES,
                latestApi to Manifest.permission.READ_MEDIA_IMAGES,
            )
        for ((sdkInt, permission) in expected) {
            assertEquals("Photos at API $sdkInt", permission, PermissionKind.Photos.manifestPermissionFor(sdkInt))
        }
    }

    @Test
    fun cameraAndMicrophoneAreUnversionedAboveTheFloor() {
        for (sdkInt in listOf(Api.MIN_API, 26, 29, 32, 33, 34, latestApi)) {
            assertEquals(Manifest.permission.CAMERA, PermissionKind.Camera.manifestPermissionFor(sdkInt))
            assertEquals(Manifest.permission.RECORD_AUDIO, PermissionKind.Microphone.manifestPermissionFor(sdkInt))
        }
        assertNull(PermissionKind.Camera.manifestPermissionFor(Api.BELOW_MIN_API))
        assertNull(PermissionKind.Microphone.manifestPermissionFor(Api.BELOW_MIN_API))
    }

    @Test
    fun trackingHasNoAndroidPermissionAtAnyLevel() {
        assertNull(PermissionKind.Tracking.manifestPermission)
        for (sdkInt in listOf(21, Api.MIN_API, 33, 34, latestApi)) {
            assertNull(PermissionKind.Tracking.manifestPermissionFor(sdkInt))
            assertEquals(emptyList<String>(), PermissionKind.Tracking.permissionsFor(sdkInt))
        }
    }

    @Test
    fun latestPermissionStringMatchesTheVersionedMapping() {
        // `manifestPermission` is the "newest API" shortcut; if the two ever disagree, a host that
        // reads the property would ask for a permission this OS level does not have.
        for (kind in PermissionKind.entries) {
            val fromFunction = kind.manifestPermissionFor(latestApi)
            if (kind.manifestPermission != null) {
                assertEquals("$kind", fromFunction, kind.manifestPermission)
            }
        }
    }

    @Test
    fun minApiLevelIsTheFirstLevelWithAPermissionString() {
        for (kind in PermissionKind.entries) {
            assertNull(
                "$kind must have no permission string below minApiLevel",
                kind.manifestPermissionFor(kind.minApiLevel - 1),
            )
            if (kind.minApiLevel <= latestApi) {
                assertNotNull(
                    "$kind must map to a permission string at its own minApiLevel",
                    kind.manifestPermissionFor(kind.minApiLevel),
                )
            }
        }
        assertEquals(33, PermissionKind.Notifications.minApiLevel)
        assertEquals(Int.MAX_VALUE, PermissionKind.Tracking.minApiLevel)
        // Photos is the one kind whose *floor* string is not its newest one: the media permission
        // was replaced at API 33, so `manifestPermission` (the newest) must not be read as "what to
        // ask at 24".
        assertEquals(
            Manifest.permission.READ_EXTERNAL_STORAGE,
            PermissionKind.Photos.manifestPermissionFor(PermissionKind.Photos.minApiLevel),
        )
    }

    private object Api {
        const val MIN_API = 24
        const val BELOW_MIN_API = 23
    }
}
