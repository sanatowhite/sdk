package io.sanato.appkit.permissionkit

/**
 * What the OS currently says about a [PermissionKind].
 *
 * The same seven values exist on iOS (`AppKitPermissionKit`), including [Limited] and
 * [Unsupported], so a host switches on one enum on both platforms.
 */
enum class PermissionStatus {
    /** Never asked. The only status that is certain to need a dialog. */
    NotDetermined,

    /** Full access. */
    Granted,

    /**
     * Partial access: the iOS "limited photo library" selection, or Android 14's "Select photos…"
     * answer to a media request (`READ_MEDIA_VISUAL_USER_SELECTED`).
     *
     * Usable — treated exactly like [Granted] by [PermissionDecision] — but it is kept as its own
     * value all the way out to [PermissionOutcome.Limited] so a host can offer "add more photos"
     * without ever showing a permission dialog it does not need.
     */
    Limited,

    /**
     * The user said no, at least once.
     *
     * Whether a dialog can still be shown is **not** part of the status: it is the separate
     * `canAskAgain` input to [PermissionDecision.decide]. On Android the OS cannot distinguish
     * "denied once" from "denied permanently" through `checkSelfPermission` alone — only
     * `shouldShowRequestPermissionRationale` can, and it says `false` both for "never asked" and
     * for "asked too often". Splitting the two inputs is what keeps that ambiguity out of the
     * decision table.
     */
    Denied,

    /**
     * The user declined for good (iOS) or the OS will no longer show a dialog (Android). Only the
     * system settings screen can change this: [PermissionAction.OpenSettings].
     */
    DeniedPermanently,

    /** Blocked by policy — parental controls / device management. The user cannot grant it either. */
    Restricted,

    /**
     * This kind does not exist on this platform or OS level: [PermissionKind.Tracking] on Android
     * (no ATT), any kind below its [PermissionKind.minApiLevel].
     */
    Unsupported,
}
