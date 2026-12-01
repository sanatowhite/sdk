package io.sanato.appkit.permissionkit

/**
 * The single point where a permission dialog is actually launched.
 *
 * A `fun interface` on purpose: in production the host hands in
 * [LauncherPermissionRequester] (a Compose `rememberLauncherForActivityResult` launcher), in tests
 * it is a lambda that returns a canned result map. That is what keeps [AndroidPermissionGateway]
 * and [PermissionCoordinator] testable without an Activity.
 *
 * Implementations are **not** required to be safe against overlapping calls — the platform cannot
 * show two permission dialogs at once. [PermissionCoordinator] already coalesces per kind and
 * [LauncherPermissionRequester] serializes whatever is left.
 */
fun interface PermissionRequester {
    /**
     * Asks the OS for [permissions] (already resolved for the current API level by
     * [PermissionKind.permissionsFor]) and suspends until the user has answered.
     *
     * Returns the per-permission result, exactly the map
     * `ActivityResultContracts.RequestMultiplePermissions` produces. A permission that is absent
     * from the map must be treated as denied — [AndroidPermissionRules.statusAfterRequest] does.
     */
    suspend fun request(permissions: List<String>): Map<String, Boolean>
}
