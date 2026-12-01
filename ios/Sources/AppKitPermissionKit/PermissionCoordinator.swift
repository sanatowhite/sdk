import Foundation

/// Executes a `PermissionDecision`: reads the OS state, and does exactly what the decision says —
/// including nothing.
///
/// This type exists for one invariant, and it is worth stating as a rule rather than as a feature:
/// **`request()` is only ever called when the decision is `.request` or
/// `.showRationaleThenRequest`.** Every other action (`.openSettings`, `.doNothing`) must leave the
/// gateway's prompt untouched. A coordinator that "just asks and sees what happens" produces the
/// classic bug: on iOS the answer to a prompt that will not appear arrives immediately with the old
/// status, so the host either retries forever or silently proceeds without permission.
///
/// An `actor` because two screens can legitimately ask for the camera at the same time. Concurrent
/// `ensure` calls for the same kind share **one** system prompt (single-flight, the same
/// in-flight-`Task` shape as `SingleFlightTokenRefresh` in `AppKitAuthNetBridge`): stacked prompts
/// are the visible symptom, and seven callers carrying a stale status is the real damage.
public actor PermissionCoordinator {
    private let gateway: any PermissionGateway
    private let decision: PermissionDecision

    /// One entry per kind currently being prompted. Cleared as soon as the prompt resolves, so a
    /// later `ensure` is a fresh attempt rather than a cached answer.
    private var inFlight: [PermissionKind: Task<PermissionStatus, Never>] = [:]

    public init(gateway: any PermissionGateway, decision: PermissionDecision = PermissionDecision()) {
        self.gateway = gateway
        self.decision = decision
    }

    /// Ensures one permission, executing the decision.
    public func ensure(_ kind: PermissionKind) async -> PermissionOutcome {
        let snapshot = await snapshot(of: kind)
        switch snapshot.action {
        case .request, .showRationaleThenRequest:
            return PermissionOutcome(status: await requestOnce(kind))
        case .openSettings:
            // The prompt cannot appear, so Settings is the only honest next step. If it cannot be
            // opened either, report the permission's own state rather than a fake `.openedSettings`.
            return await openSettingsOr(fallback: PermissionOutcome(status: snapshot.status))
        case .doNothing:
            return PermissionOutcome(status: snapshot.status)
        }
    }

    /// Ensures a batch of permissions **without stacking system dialogs**: at most one prompt is
    /// shown, for the kind the plan picked (see `PermissionDecision.plan`).
    public func ensure(_ kinds: [PermissionKind]) async -> PermissionOutcome {
        guard !kinds.isEmpty else {
            // Nothing was asked for, so nothing was granted. `.unsupported` keeps a caller that
            // treats `.granted` as "go ahead" from proceeding on an empty list.
            return .unsupported
        }

        // Read every status first: the plan has to see the whole batch before it can decide that
        // "some permanently denied kind exists" must lose to "some kind is still askable".
        var statuses: [PermissionKind: PermissionStatus] = [:]
        var askable: [PermissionKind: Bool] = [:]
        for kind in kinds where statuses[kind] == nil {
            let status = await gateway.status(kind)
            statuses[kind] = status
            // `canAskAgain` is only meaningful for a denied kind; asking about anything else costs
            // a platform round-trip and can only produce a value nobody reads.
            if status == .denied {
                askable[kind] = await gateway.canAskAgain(kind)
            }
        }

        let action = decision.plan(for: kinds, statuses: statuses, statusesCanAskAgain: askable)
        switch action {
        case .request, .showRationaleThenRequest:
            guard let target = decision.requestableKind(
                in: kinds,
                statuses: statuses,
                statusesCanAskAgain: askable
            ) else {
                // Unreachable: `plan` only returns a request action when `requestableKind` found
                // one. Kept as a guard so a future divergence fails closed instead of prompting.
                return .unsupported
            }
            return PermissionOutcome(status: await requestOnce(target))
        case .openSettings:
            // The fallback is the state of the kind that only Settings can fix — the first one in
            // the caller's order, named by the same function that made `plan` choose `.openSettings`.
            let blocked = decision.blockedKind(
                in: kinds,
                statuses: statuses,
                statusesCanAskAgain: askable
            )
            let fallback = PermissionOutcome(status: blocked.flatMap { statuses[$0] } ?? .unsupported)
            return await openSettingsOr(fallback: fallback)
        case .doNothing:
            return PermissionOutcome.aggregate(kinds.compactMap { statuses[$0] })
        }
    }

    /// The action `ensure` would take for this kind, without taking it.
    ///
    /// For a host that wants to explain itself before anything happens (e.g. show its own pre-prompt
    /// sheet when the answer is `.request`).
    public func decision(for kind: PermissionKind) async -> PermissionAction {
        await snapshot(of: kind).action
    }

    /// Opens Settings directly. Does not touch any permission state.
    public func openSettings() async -> Bool {
        await gateway.openSettings()
    }

    // MARK: - Internals

    private func snapshot(of kind: PermissionKind) async -> (status: PermissionStatus, action: PermissionAction) {
        let status = await gateway.status(kind)
        let canAskAgain = status == .denied ? await gateway.canAskAgain(kind) : false
        return (status, decision.decide(kind: kind, status: status, canAskAgain: canAskAgain))
    }

    /// Single-flight: concurrent callers for the same kind await the same prompt.
    ///
    /// The `await` inside the actor is what makes this work: the actor is re-entrant at that point,
    /// so a second caller enters, finds the entry, and awaits the *same* `Task` instead of starting
    /// a second prompt. `defer` clears the entry only after the prompt resolved, which is why a
    /// later `ensure` still prompts again (a user may have revoked the permission in Settings).
    private func requestOnce(_ kind: PermissionKind) async -> PermissionStatus {
        if let inFlight = inFlight[kind] {
            return await inFlight.value
        }
        let task = Task { [gateway] in
            await gateway.request(kind)
        }
        inFlight[kind] = task
        defer { inFlight[kind] = nil }
        return await task.value
    }

    private func openSettingsOr(fallback: PermissionOutcome) async -> PermissionOutcome {
        let opened = await gateway.openSettings()
        return opened ? .openedSettings : fallback
    }
}
