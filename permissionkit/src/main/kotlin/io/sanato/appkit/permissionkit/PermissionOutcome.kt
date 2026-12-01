package io.sanato.appkit.permissionkit

/**
 * The result a host acts on after [PermissionCoordinator.ensure] — [PermissionStatus] minus
 * [PermissionStatus.NotDetermined], which never survives an `ensure` (it was either resolved by a
 * dialog or the request was not possible at all), plus [OpenedSettings].
 *
 * [Limited] is preserved as its own value rather than collapsed into [Granted]: "the user gave you
 * some photos" and "the user gave you all photos" lead to different UI, and the module exists so
 * that distinction is not lost at the call site.
 */
enum class PermissionOutcome {
    /** Full access. */
    Granted,

    /** Partial access (iOS limited photo library / Android 14 partial media access). Usable. */
    Limited,

    /** Declined, but the OS will still show a dialog — the host may explain and ask again later. */
    Denied,

    /** Declined for good. Only [PermissionCoordinator.openSettings] can change this. */
    PermanentlyDenied,

    /** Blocked by device policy. Neither the dialog nor the settings screen helps. */
    Restricted,

    /** This kind does not exist on this platform or OS level. Treat as "nothing to ask" (proceed). */
    Unsupported,

    /** The app's settings screen was opened — the answer comes back asynchronously, after the user returns. */
    OpenedSettings,
}
