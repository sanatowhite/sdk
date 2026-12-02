import Foundation

/// The permission state machine. **Pure logic — no framework, no async, no ambient state.**
///
/// Every rule here answers one question: "is a system dialog actually going to appear if I ask
/// now?" Getting that wrong is not a cosmetic bug — asking when the OS will not prompt makes the
/// call return instantly with the old (denied) status, so the user sees no dialog, the feature
/// stays blocked, and nothing explains why.
///
/// The single-kind rule table (`decide`):
///
/// | status | `canAskAgain` | action |
/// |---|---|---|
/// | `.notDetermined` | either | `.request` |
/// | `.denied` | `true` | `.showRationaleThenRequest` |
/// | `.denied` | `false` | `.openSettings` |
/// | `.deniedPermanently` | either (ignored) | `.openSettings` |
/// | `.restricted` | either | `.doNothing` |
/// | `.unsupported` | either | `.doNothing` |
/// | `.granted` | either | `.doNothing` |
/// | `.limited` | either | `.doNothing` |
///
/// The batch rule table (`plan`), evaluated in the given kind order:
///
/// | situation | action |
/// |---|---|
/// | empty list | `.doNothing` |
/// | some kind is `.notDetermined` → the **first** such kind decides | `.request` |
/// | else some kind is `.denied` and askable → the **first** such kind decides | `.showRationaleThenRequest` |
/// | else some kind is `.deniedPermanently`, or `.denied` and not askable | `.openSettings` |
/// | else (all granted / limited / restricted / unsupported) | `.doNothing` |
///
/// The third row is the one that matters: a permanently denied kind **loses** to any kind that can
/// still be asked, because sending the user to Settings while another permission has never been
/// requested wastes the one useful interaction they are willing to give you.
public struct PermissionDecision: Sendable {
    public init() {}

    /// The action for one kind.
    ///
    /// - Parameter kind: carried for signature parity with the Android half and for a future
    ///   per-kind rule. It deliberately does **not** influence the result today: everything
    ///   kind-specific (whether this platform has the capability, whether a second prompt is
    ///   possible) is already encoded in `status` and `canAskAgain` by the gateway. Keeping the
    ///   decision kind-independent is what lets the whole matrix be tested as 7 × 2 rows.
    public func decide(
        kind: PermissionKind,
        status: PermissionStatus,
        canAskAgain: Bool
    ) -> PermissionAction {
        switch status {
        case .notDetermined:
            return .request
        case .denied:
            // A denial that can be re-asked is a *rationale* situation, not a bare prompt: the user
            // already said no once, so re-prompting with no explanation is how you get a second no.
            return canAskAgain ? .showRationaleThenRequest : .openSettings
        case .deniedPermanently:
            // `canAskAgain` is ignored here on purpose: a stale `true` from a gateway must not
            // resurrect the prompt path for a permission the OS has already stopped asking about.
            return .openSettings
        case .granted, .limited, .restricted, .unsupported:
            return .doNothing
        }
    }

    /// The action for a batch of kinds — the form a host should call before stacking several
    /// permission prompts on top of each other, which iOS does not allow (a second dialog can only
    /// follow the first one's answer, and stacking them anyway silently drops all but one).
    ///
    /// - Parameters:
    ///   - statuses: a kind missing from this map is treated as `.unsupported`, i.e. skipped. It is
    ///     **not** treated as `.notDetermined`: prompting for a permission the caller never
    ///     supplied a status for is exactly the "dialog out of nowhere" complaint.
    ///   - statusesCanAskAgain: a kind missing from this map reads as `false` (not askable).
    ///     Guessing `true` would produce a prompt that never appears.
    public func plan(
        for kinds: [PermissionKind],
        statuses: [PermissionKind: PermissionStatus],
        statusesCanAskAgain: [PermissionKind: Bool]
    ) -> PermissionAction {
        if let kind = requestableKind(
            in: kinds,
            statuses: statuses,
            statusesCanAskAgain: statusesCanAskAgain
        ) {
            return decide(
                kind: kind,
                status: status(of: kind, in: statuses),
                canAskAgain: askable(kind, in: statusesCanAskAgain)
            )
        }
        return blockedKind(
            in: kinds,
            statuses: statuses,
            statusesCanAskAgain: statusesCanAskAgain
        ) != nil ? .openSettings : .doNothing
    }

    /// The kind the caller should actually prompt for, or `nil` when no kind can be asked.
    ///
    /// This is the single source of the "which kind wins" precedence: `plan` uses it to pick the
    /// action, and `PermissionCoordinator` uses it to pick the kind, so the two can never disagree
    /// about *which* dialog the plan was talking about.
    public func requestableKind(
        in kinds: [PermissionKind],
        statuses: [PermissionKind: PermissionStatus],
        statusesCanAskAgain: [PermissionKind: Bool]
    ) -> PermissionKind? {
        for kind in kinds {
            switch status(of: kind, in: statuses) {
            case .notDetermined:
                return kind
            case .denied where askable(kind, in: statusesCanAskAgain):
                return kind
            default:
                continue
            }
        }
        return nil
    }

    /// The first kind in the batch whose state only Settings can fix — `.deniedPermanently`, or a
    /// `.denied` that can no longer be asked — in caller order, or `nil` when there is none.
    ///
    /// `plan` uses it to decide that `.openSettings` is the answer, and `PermissionCoordinator` uses
    /// it to name the permission in the outcome, so "which kind made us open Settings" also has one
    /// implementation.
    public func blockedKind(
        in kinds: [PermissionKind],
        statuses: [PermissionKind: PermissionStatus],
        statusesCanAskAgain: [PermissionKind: Bool]
    ) -> PermissionKind? {
        kinds.first { kind in
            switch status(of: kind, in: statuses) {
            case .deniedPermanently:
                return true
            case .denied:
                return !askable(kind, in: statusesCanAskAgain)
            default:
                return false
            }
        }
    }

    /// The status of a kind in a batch. A kind the caller supplied no status for is `.unsupported`,
    /// i.e. skipped — **not** `.notDetermined`, which would prompt for a permission nobody asked
    /// about. This is the only place that default lives: `plan` and `requestableKind` both read it
    /// through here, so they can never disagree about what an absent entry means.
    private func status(of kind: PermissionKind, in statuses: [PermissionKind: PermissionStatus]) -> PermissionStatus {
        statuses[kind] ?? .unsupported
    }

    /// Whether a kind in a batch can still be prompted for. Absent reads as `false`: guessing `true`
    /// produces a prompt the OS will never show.
    private func askable(_ kind: PermissionKind, in statusesCanAskAgain: [PermissionKind: Bool]) -> Bool {
        statusesCanAskAgain[kind] ?? false
    }
}
