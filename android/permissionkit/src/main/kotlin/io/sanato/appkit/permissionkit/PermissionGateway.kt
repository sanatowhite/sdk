package io.sanato.appkit.permissionkit

/**
 * Everything [PermissionCoordinator] needs from the platform, and the only seam between the pure
 * decision logic and Android.
 *
 * Split into four single-purpose members rather than one `checkAndRequest` call because the
 * decision needs them at different moments: [status] and [canAskAgain] to *decide*, [request] only
 * when the decision allows it, and [openSettings] for the case where no dialog is possible any more.
 *
 * Implemented by [AndroidPermissionGateway] in production and by a fake in tests. The iOS mirror
 * has the same four members, so the coordinator ports line for line.
 */
interface PermissionGateway {
    /** Current state of [kind], read from the platform. Never suspends: no dialog is involved. */
    fun status(kind: PermissionKind): PermissionStatus

    /**
     * Shows the system dialog for [kind] and suspends until the user answers, then returns the
     * resulting status.
     *
     * Must only be called when [PermissionDecision.decide] allowed it — [PermissionCoordinator]
     * enforces that, but a direct caller is expected to go through the coordinator.
     */
    suspend fun request(kind: PermissionKind): PermissionStatus

    /** Opens the app's settings screen. Returns `false` if it could not be opened. */
    suspend fun openSettings(): Boolean

    /**
     * Whether the OS will still show a dialog for [kind].
     *
     * Only meaningful for [PermissionStatus.Denied]: `shouldShowRequestPermissionRationale`
     * returns `false` both for "never asked" and for "asked too often", so this flag alone cannot
     * tell [PermissionStatus.NotDetermined] from [PermissionStatus.DeniedPermanently] — [status]
     * has to answer that part.
     */
    fun canAskAgain(kind: PermissionKind): Boolean
}
