package io.sanato.appkit.permissionkit

import android.Manifest
import android.annotation.SuppressLint
import android.os.Build

// InlinedApi: every "too new" reference below is a `static final String` permission *name*, which
// javac/kotlinc copy into the bytecode as a literal — reading it on an older device cannot crash.
// The values are only ever used behind the `sdkInt` checks in permissionsFor(), so lint's
// "field requires API level N" warning does not describe a real risk here.

/**
 * One capability a host can ask for.
 *
 * Exactly five kinds, on purpose: this is the set every forked app was re-implementing by hand,
 * and the same five exist in the iOS mirror (`AppKitPermissionKit`), so host feature code reads
 * the same on both platforms.
 *
 * **The permission string is a function of the OS level, not a constant** ([manifestPermissionFor]).
 * `POST_NOTIFICATIONS` only exists from API 33, and the media read permission was replaced twice
 * (`READ_EXTERNAL_STORAGE` → `READ_MEDIA_IMAGES` at 33, then the API 34 partial-access split).
 * Keeping that mapping a pure function is what lets every rule in this module be unit-tested on
 * the JVM without a device or an emulator.
 *
 * This module deliberately declares **no** `<uses-permission>` in its own manifest: which kinds a
 * host uses is the host's decision, and manifest merging would otherwise force every consumer to
 * ship `CAMERA` / `RECORD_AUDIO` / ... even when it uses none of them.
 */
@SuppressLint("InlinedApi")
enum class PermissionKind(
    /**
     * The permission string that carries this kind's state on the newest API level, or `null` when
     * the platform has no runtime permission for this kind at any level ([Tracking]).
     * Version-dependent by nature — use [manifestPermissionFor] for anything that runs on a device.
     */
    val manifestPermission: String?,
    /**
     * First API level at which this kind is backed by a runtime permission at all. Below it,
     * [permissionsFor] is empty and [manifestPermissionFor] is `null`.
     */
    val minApiLevel: Int,
) {
    Camera(Manifest.permission.CAMERA, Build.VERSION_CODES.N),
    Microphone(Manifest.permission.RECORD_AUDIO, Build.VERSION_CODES.N),

    /**
     * Photo library access. `READ_EXTERNAL_STORAGE` below API 33, `READ_MEDIA_IMAGES` from 33.
     * On API 34+ the user can answer a `READ_MEDIA_IMAGES` request with "Select photos…", which
     * grants only [partialAccessPermissionFor] — that is [PermissionStatus.Limited], not a denial.
     * A host that wants to *receive* `Limited` must also declare
     * `android.permission.READ_MEDIA_VISUAL_USER_SELECTED` in its manifest.
     */
    Photos(Manifest.permission.READ_MEDIA_IMAGES, Build.VERSION_CODES.N),

    /**
     * Notification posting. There is no runtime permission below API 33 — the OS allows
     * notifications unless the user turned them off in system settings, which is why
     * [AndroidPermissionGateway] reports [PermissionStatus.Granted] / [PermissionStatus.Denied]
     * from the notification manager there instead of [PermissionStatus.Unsupported].
     */
    Notifications(Manifest.permission.POST_NOTIFICATIONS, Build.VERSION_CODES.TIRAMISU),

    /**
     * App Tracking Transparency, for signature parity with iOS.
     *
     * Android has no ATT equivalent, so [AndroidPermissionGateway] always reports
     * [PermissionStatus.Unsupported] for it and [PermissionDecision] answers
     * [PermissionAction.DoNothing]. A host can therefore gate an "ask for tracking" call on this
     * kind unconditionally and get the right behaviour on both platforms.
     */
    Tracking(null, Int.MAX_VALUE),
    ;

    /**
     * Every permission to declare and request for this kind on [sdkInt], in request order.
     *
     * Empty means "there is nothing to ask the user for" — either the kind does not exist on this
     * platform ([Tracking]) or the OS level has no runtime permission for it (API < 33 for
     * [Notifications], API < 24 for the rest).
     */
    @Suppress("DEPRECATION") // READ_EXTERNAL_STORAGE is the only media permission below API 33.
    fun permissionsFor(sdkInt: Int): List<String> =
        when (this) {
            Tracking -> {
                emptyList()
            }

            Camera -> {
                if (sdkInt >= minApiLevel) listOf(Manifest.permission.CAMERA) else emptyList()
            }

            Microphone -> {
                if (sdkInt >= minApiLevel) listOf(Manifest.permission.RECORD_AUDIO) else emptyList()
            }

            Photos -> {
                when {
                    sdkInt >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> {
                        listOf(
                            Manifest.permission.READ_MEDIA_IMAGES,
                            Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
                        )
                    }

                    sdkInt >= Build.VERSION_CODES.TIRAMISU -> {
                        listOf(Manifest.permission.READ_MEDIA_IMAGES)
                    }

                    sdkInt >= minApiLevel -> {
                        listOf(Manifest.permission.READ_EXTERNAL_STORAGE)
                    }

                    else -> {
                        emptyList()
                    }
                }
            }

            Notifications -> {
                if (sdkInt >= minApiLevel) listOf(Manifest.permission.POST_NOTIFICATIONS) else emptyList()
            }
        }

    /**
     * The single permission whose grant state *is* this kind's state on [sdkInt], or `null` when
     * there is nothing to read ([Tracking], or below [minApiLevel] / 33 for [Notifications]).
     *
     * This is the first entry of [permissionsFor]: on API 34+ [Photos] also requests the
     * partial-access permission, but `READ_MEDIA_IMAGES` is still the one that says
     * "full access or not" — a granted `READ_MEDIA_IMAGES` is [PermissionStatus.Granted] even when
     * the partial one is granted too.
     */
    fun manifestPermissionFor(sdkInt: Int): String? = permissionsFor(sdkInt).firstOrNull()

    /**
     * The permission the user is granted when they answer a [Photos] request with "Select photos…"
     * on API 34+, or `null` on every other kind and OS level.
     *
     * Not a thing to request on its own — [permissionsFor] already includes it alongside
     * `READ_MEDIA_IMAGES`. It is exposed so hosts can tell "limited" apart from "denied" in their
     * own permission bookkeeping.
     */
    fun partialAccessPermissionFor(sdkInt: Int): String? =
        if (this == Photos && sdkInt >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED
        } else {
            null
        }
}
