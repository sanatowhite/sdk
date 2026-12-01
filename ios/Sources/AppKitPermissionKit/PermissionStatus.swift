import Foundation

/// The state a permission is in, as the OS reports it — one enum for every kind, so a host switch
/// statement never has to know which framework answered.
public enum PermissionStatus: String, CaseIterable, Sendable {
    /// Never asked (or the answer was reset, e.g. by reinstalling). The only status that
    /// guarantees a system dialog can still be shown.
    case notDetermined
    case granted
    /// Access was granted for *some* content only. Today that is Photos' "selected photos"
    /// (`.limited`); it must never be collapsed into `.granted`, because a host that believes it
    /// has full access will silently show the handful of assets the user picked and nothing else.
    case limited
    /// The user said no. Whether the OS can ask again is *not* encoded here — see
    /// `PermissionGateway.canAskAgain(_:)`.
    case denied
    /// The OS will never show the prompt again for this app (iOS itself has no such state; the
    /// gateway reports it after a denied prompt, or when the platform has been told not to ask).
    /// Only Settings can change it, which is why it maps straight to `.openSettings`.
    case deniedPermanently
    /// Denied by policy the user cannot change in Settings: parental controls / MDM / Screen Time.
    /// Asking is pointless *and* the prompt never appears, so this maps to `.doNothing`.
    case restricted
    /// This platform or build does not have the capability at all (e.g. `.tracking` on macOS).
    /// Never prompt, never open Settings: there is nothing to grant.
    case unsupported
}
