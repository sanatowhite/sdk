package io.sanato.appkit.permissionkit

/**
 * What a host should do next about a permission. Produced only by [PermissionDecision]; never
 * inferred at a call site.
 *
 * The two "ask" values are kept apart on purpose: asking again after a denial without explaining
 * why is how apps get flagged as nagging, so [PermissionDecision] returns
 * [ShowRationaleThenRequest] — not [Request] — for every re-ask, and the host shows its rationale
 * UI before calling into [PermissionCoordinator.ensure].
 */
enum class PermissionAction {
    /** Never asked before. Show the system dialog; no rationale needed. */
    Request,

    /** Asked before and the user declined, but the OS will still show the dialog. Explain first, then ask. */
    ShowRationaleThenRequest,

    /**
     * The OS will not show a dialog any more. The only way forward is the app's settings screen.
     *
     * [PermissionCoordinator] guarantees it **never** calls the gateway's `request` for this
     * action — that call is a no-op on Android and looks like a dead button to the user.
     */
    OpenSettings,

    /** Already satisfied, or nothing this app can do ([PermissionStatus.Restricted] / [PermissionStatus.Unsupported]). */
    DoNothing,
}
