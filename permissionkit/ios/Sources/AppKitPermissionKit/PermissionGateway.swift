import Foundation

/// The only seam between the permission *decisions* and the OS.
///
/// Everything that touches AVFoundation / Photos / UserNotifications / AppTrackingTransparency is
/// behind this protocol, for two reasons: the coordinator can then be tested on a macOS host
/// against a scripted fake (the real prompts need a simulator and a human), and a host can supply
/// its own implementation (e.g. one that also writes an analytics event, or a stub in its own tests).
///
/// `Sendable` because the coordinator is an actor and may call it from any task.
public protocol PermissionGateway: Sendable {
    /// The current status. Must never prompt and must never block for long.
    func status(_ kind: PermissionKind) async -> PermissionStatus

    /// Show the system prompt and return the status **after** the user answered.
    ///
    /// Must be a no-op returning the current status when the OS cannot prompt any more (that is
    /// what `.openSettings` decisions are for), so a caller that gets the decision wrong still
    /// cannot hang.
    func request(_ kind: PermissionKind) async -> PermissionStatus

    /// Open this app's page in Settings (iOS: `UIApplication.openSettingsURLString`).
    /// - Returns: `false` when the URL could not be opened, so the caller does not claim success.
    func openSettings() async -> Bool

    /// Whether a system prompt for this kind can still be shown.
    ///
    /// This is the iOS stand-in for Android's `shouldShowRequestPermissionRationale`, and it is a
    /// *gateway* question rather than a decision one because the answer is platform- and
    /// prompt-history-specific: on iOS a prompt that has been answered (either way) is never shown
    /// again for that install, so in practice this is `status == .notDetermined`. A custom gateway
    /// that tracks its own "we have explained it but not asked yet" state can return `true` for a
    /// denial and unlock `PermissionAction.showRationaleThenRequest`.
    func canAskAgain(_ kind: PermissionKind) async -> Bool
}
