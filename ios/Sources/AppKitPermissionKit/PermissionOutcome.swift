import Foundation

/// What `PermissionCoordinator` did (or decided not to do) about a permission.
///
/// Kept separate from `PermissionAction` on purpose: the action is the *plan* (pure function of the
/// OS state), the outcome is what actually happened once the coordinator executed it. A host should
/// switch on the outcome, never on the action — the action is an implementation detail of "how do
/// we get there", the outcome is "what do we tell the user".
public enum PermissionOutcome: String, CaseIterable, Sendable {
    case granted
    case limited
    case denied
    case permanentlyDenied
    case restricted
    case unsupported
    /// Settings was opened for the user. It does **not** mean the permission is fixed — the user
    /// still has to flip the switch and come back; the host should re-check on `scenePhase.active`.
    case openedSettings

    /// The plain mapping from an OS status. `.notDetermined` maps to `.denied` because a prompt
    /// that ended without a grant (dismissed, interrupted, or answered "not now") did not give the
    /// caller anything — reporting `.granted` or inventing a "pending" case would let a caller
    /// start an operation it has no permission for.
    public init(status: PermissionStatus) {
        switch status {
        case .granted:
            self = .granted
        case .limited:
            self = .limited
        case .notDetermined, .denied:
            self = .denied
        case .deniedPermanently:
            self = .permanentlyDenied
        case .restricted:
            self = .restricted
        case .unsupported:
            self = .unsupported
        }
    }

    /// The single outcome for a batch that needed no action at all — i.e. every kind is already in
    /// a terminal, non-prompting state.
    ///
    /// Rules, in order:
    /// 1. `.unsupported` kinds are ignored: a capability the platform does not have cannot block a
    ///    feature that does not need it (the same reason `PermissionDecision.plan` skips them).
    /// 2. Nothing left → `.unsupported`. Never `.granted`: an empty batch authorised nothing, and a
    ///    caller that treats `.granted` as "go ahead" would run with no permission at all.
    /// 3. Otherwise the **weakest** state wins, ranked `restricted` > `limited` > `granted`. A batch
    ///    of [`.granted`, `.limited`] is `.limited`: "all granted" is a claim the host would act on,
    ///    and limited photo access is not that claim.
    static func aggregate(_ statuses: [PermissionStatus]) -> PermissionOutcome {
        var weakest: PermissionOutcome?
        for status in statuses where status != .unsupported {
            let outcome = PermissionOutcome(status: status)
            switch outcome {
            case .granted:
                if weakest == nil { weakest = .granted }
            case .limited:
                if weakest == nil || weakest == .granted { weakest = .limited }
            default:
                // restricted / denied / permanentlyDenied are terminal answers for the whole
                // batch: they cannot be improved by any other kind's result.
                weakest = outcome
            }
        }
        return weakest ?? .unsupported
    }
}
