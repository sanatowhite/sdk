package io.sanato.appkit.permissionkit

/**
 * The pure permission state machine: status + "can we still ask" in, [PermissionAction] out.
 *
 * Stateless and Android-free by construction — that is the whole point of the module. Every rule
 * here is a table row with a test next to it, so a host never re-derives "maybe permanently denied"
 * from `shouldShowRequestPermissionRationale` at a call site (which is where forked apps kept
 * getting it wrong: an empty dialog, or a request that no longer does anything).
 */
object PermissionDecision {
    /**
     * The action for one kind. This is the single source of truth for [PermissionCoordinator]:
     * it never requests anything [decide] did not answer with [PermissionAction.Request] or
     * [PermissionAction.ShowRationaleThenRequest].
     *
     * | [status] | `canAskAgain` | action |
     * |---|---|---|
     * | [PermissionStatus.NotDetermined] | any | [PermissionAction.Request] |
     * | [PermissionStatus.Granted] | any | [PermissionAction.DoNothing] |
     * | [PermissionStatus.Limited] | any | [PermissionAction.DoNothing] (usable access) |
     * | [PermissionStatus.Denied] | `true` | [PermissionAction.ShowRationaleThenRequest] |
     * | [PermissionStatus.Denied] | `false` | [PermissionAction.OpenSettings] |
     * | [PermissionStatus.DeniedPermanently] | any | [PermissionAction.OpenSettings] |
     * | [PermissionStatus.Restricted] | any | [PermissionAction.DoNothing] |
     * | [PermissionStatus.Unsupported] | any | [PermissionAction.DoNothing] |
     *
     * Two rows deserve their reasoning spelled out:
     * - `Denied && canAskAgain` is [PermissionAction.ShowRationaleThenRequest], not
     *   [PermissionAction.Request]: the user already said no once, so explaining why before the
     *   second dialog is the honest default. A host that disagrees may treat both "ask" values the
     *   same way.
     * - [PermissionStatus.Restricted] and [PermissionStatus.Unsupported] never produce a request:
     *   no dialog can change either, so asking would be a no-op button.
     *
     * `canAskAgain` is ignored for every status except [PermissionStatus.Denied] — for an already
     * granted kind it is meaningless, and for [PermissionStatus.NotDetermined] the OS cannot answer
     * it correctly (`shouldShowRequestPermissionRationale` is `false` both for "never asked" and
     * for "permanently denied"), which is exactly why the two inputs are separate.
     *
     * @param kind accepted for API parity with the iOS mirror and for future per-kind rules; today
     *   every rule is status-driven, so the argument is not read.
     */
    @Suppress("UNUSED_PARAMETER")
    fun decide(
        kind: PermissionKind,
        status: PermissionStatus,
        canAskAgain: Boolean,
    ): PermissionAction =
        when (status) {
            PermissionStatus.NotDetermined -> {
                PermissionAction.Request
            }

            PermissionStatus.Granted, PermissionStatus.Limited -> {
                PermissionAction.DoNothing
            }

            PermissionStatus.Denied -> {
                if (canAskAgain) PermissionAction.ShowRationaleThenRequest else PermissionAction.OpenSettings
            }

            PermissionStatus.DeniedPermanently -> {
                PermissionAction.OpenSettings
            }

            PermissionStatus.Restricted, PermissionStatus.Unsupported -> {
                PermissionAction.DoNothing
            }
        }

    /**
     * The batch form: one action for a whole feature's worth of kinds, so a host never pops two
     * dialogs back to back.
     *
     * Precedence — "requestable" means [decide] answered [PermissionAction.Request] or
     * [PermissionAction.ShowRationaleThenRequest]:
     *
     * | kinds | action |
     * |---|---|
     * | empty | [PermissionAction.DoNothing] |
     * | at least one requestable | the first requestable kind's decision, in [kinds] order |
     * | none requestable, at least one [PermissionAction.OpenSettings] | [PermissionAction.OpenSettings] |
     * | none requestable, none blocked | [PermissionAction.DoNothing] |
     *
     * So `OpenSettings` wins over "do nothing" but loses to anything still askable: a feature that
     * needs camera *and* microphone is not blocked just because the camera was denied for good —
     * the microphone can still be asked for, and blocking the user on the camera would be wrong.
     *
     * Granted / Limited / Unsupported / Restricted kinds fall through [decide] to
     * [PermissionAction.DoNothing] and therefore never influence the result.
     *
     * A kind missing from [statuses] is treated as [PermissionStatus.NotDetermined]: "we know
     * nothing about it" must not silently read as "blocked".
     *
     * @param canAskAgain consulted per kind; called at most once per distinct kind.
     */
    fun plan(
        kinds: List<PermissionKind>,
        statuses: Map<PermissionKind, PermissionStatus>,
        canAskAgain: (PermissionKind) -> Boolean,
    ): PermissionAction {
        var firstRequestable: PermissionAction? = null
        var blocked = false
        for (kind in kinds.distinct()) {
            val status = statuses[kind] ?: PermissionStatus.NotDetermined
            when (val action = decide(kind, status, canAskAgain(kind))) {
                PermissionAction.Request, PermissionAction.ShowRationaleThenRequest -> {
                    if (firstRequestable == null) firstRequestable = action
                }

                PermissionAction.OpenSettings -> {
                    blocked = true
                }

                PermissionAction.DoNothing -> {
                    // Already satisfied, restricted, or unsupported: never influences the plan.
                }
            }
        }
        return firstRequestable ?: if (blocked) PermissionAction.OpenSettings else PermissionAction.DoNothing
    }
}
