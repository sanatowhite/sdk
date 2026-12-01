package io.sanato.appkit.permissionkit

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * The facade a host actually calls: it reads the gateway, asks [PermissionDecision] what to do, and
 * then either asks the OS or opens the settings screen.
 *
 * **The invariant this class exists to enforce:** `gateway.request` is only called when
 * [PermissionDecision.decide] (or [PermissionDecision.plan] for the batch form) answered
 * [PermissionAction.Request] or [PermissionAction.ShowRationaleThenRequest]. It is *never* called
 * for [PermissionAction.OpenSettings] ("the dialog is gone, the user would see nothing happen") or
 * [PermissionAction.DoNothing] ("already granted, or nothing can be done"). Every forked app that
 * hand-rolled this got at least one of those two cases wrong.
 *
 * **Single-flight.** Concurrent or duplicate [ensure] calls for the same kind share one request:
 * the first caller drives the dialog, later callers await its outcome and do not open a second one.
 * This is the Android counterpart of iOS's `SingleFlightTokenRefresh` — same reasoning (a repeated
 * `ensure` call from a re-entered button must not stack identical requests), different payload.
 *
 * Stateless apart from the in-flight map, so one instance can be shared by a whole app: every
 * member is safe to call from any coroutine context. The gateway it wraps is not — an
 * `ActivityResultLauncher` belongs to the main thread — but that is the gateway's contract, not
 * this class's.
 */
class PermissionCoordinator(
    private val gateway: PermissionGateway,
) {
    private val inFlightLock = Mutex()
    private val inFlight = mutableMapOf<PermissionKind, CompletableDeferred<PermissionOutcome>>()

    /**
     * What to do about [kind] right now, without asking anything. Cheap enough to call from a
     * composable or a view rebuild — the naive "ask again" button needs this to know whether it
     * should say "Allow" or "Open settings".
     */
    fun decision(kind: PermissionKind): PermissionAction =
        PermissionDecision.decide(kind, gateway.status(kind), gateway.canAskAgain(kind))

    /** Opens the app's settings screen. Returns `false` if it could not be opened. */
    suspend fun openSettings(): Boolean = gateway.openSettings()

    /**
     * Resolves [kind] end to end: decide → (maybe) request → outcome.
     *
     * - [PermissionAction.DoNothing] returns the current status as an outcome without asking.
     * - [PermissionAction.OpenSettings] opens the settings screen and returns
     *   [PermissionOutcome.OpenedSettings], or — if the screen could not be opened — the current
     *   status as an outcome, so the caller still learns that nothing changed.
     *   `request` is not called in either case.
     * - [PermissionAction.Request] / [PermissionAction.ShowRationaleThenRequest] requests once and
     *   maps the returned status (see [outcomeOf]).
     *
     * Coalesces with any other in-flight `ensure` for the same kind.
     */
    suspend fun ensure(kind: PermissionKind): PermissionOutcome =
        when (val action = decision(kind)) {
            PermissionAction.Request, PermissionAction.ShowRationaleThenRequest -> requestCoalesced(kind)
            PermissionAction.OpenSettings, PermissionAction.DoNothing -> settleWithoutRequest(kind, action)
        }

    /**
     * The batch form: resolves the plan for [kinds] and acts on it **once**.
     *
     * - [PermissionAction.DoNothing] → no request, an aggregate of the current statuses
     *   ([aggregateOf]): any `Restricted` wins, then any permanent denial, then `Limited`, then
     *   `Unsupported`, else `Granted`.
     * - [PermissionAction.OpenSettings] → the settings screen, exactly like [ensure] for one kind,
     *   and again without ever calling `request`.
     * - [PermissionAction.Request] / [PermissionAction.ShowRationaleThenRequest] → **one** kind is
     *   requested: the first requestable one in [kinds] order, i.e. the kind the plan picked. This
     *   is what "never shows two dialogs in a row" means in practice — a second kind is left
     *   `NotDetermined` for the next call rather than stacked onto the same user action.
     *
     * So `ensure(kinds)` is one dialog at most. A host that wants every kind resolved asks the ones
     * that matter with [ensure] individually, or calls the batch form again afterwards.
     */
    suspend fun ensure(kinds: List<PermissionKind>): PermissionOutcome {
        val distinct = kinds.distinct()
        val statuses = distinct.associateWith { gateway.status(it) }
        return when (PermissionDecision.plan(distinct, statuses, gateway::canAskAgain)) {
            PermissionAction.OpenSettings -> {
                if (gateway.openSettings()) PermissionOutcome.OpenedSettings else aggregateOf(distinct, statuses)
            }

            PermissionAction.DoNothing -> {
                aggregateOf(distinct, statuses)
            }

            PermissionAction.Request, PermissionAction.ShowRationaleThenRequest -> {
                val target =
                    distinct.firstOrNull {
                        val action = PermissionDecision.decide(it, statuses.getValue(it), gateway.canAskAgain(it))
                        action == PermissionAction.Request || action == PermissionAction.ShowRationaleThenRequest
                    }
                // plan() answered with an "ask" action, so a requestable kind exists; the fallback
                // keeps the function total if a gateway changes its mind between the two calls.
                if (target == null) aggregateOf(distinct, statuses) else requestCoalesced(target)
            }
        }
    }

    private suspend fun settleWithoutRequest(
        kind: PermissionKind,
        action: PermissionAction,
    ): PermissionOutcome {
        if (action == PermissionAction.OpenSettings && gateway.openSettings()) {
            return PermissionOutcome.OpenedSettings
        }
        return outcomeOf(kind, gateway.status(kind))
    }

    /**
     * Maps a status onto the host-facing outcome. Re-reads [PermissionGateway.canAskAgain] instead
     * of trusting [status] alone, so a denial that *became* permanent while the dialog was open
     * (the Android "Don't ask again" checkbox, or the second denial of an iOS two-step prompt) ends
     * up as [PermissionOutcome.PermanentlyDenied] rather than a `Denied` the host would keep
     * re-asking for.
     */
    private fun outcomeOf(
        kind: PermissionKind,
        status: PermissionStatus,
    ): PermissionOutcome =
        when (status) {
            PermissionStatus.Granted -> {
                PermissionOutcome.Granted
            }

            PermissionStatus.Limited -> {
                PermissionOutcome.Limited
            }

            PermissionStatus.Denied -> {
                if (gateway.canAskAgain(kind)) PermissionOutcome.Denied else PermissionOutcome.PermanentlyDenied
            }

            PermissionStatus.DeniedPermanently -> {
                PermissionOutcome.PermanentlyDenied
            }

            PermissionStatus.Restricted -> {
                PermissionOutcome.Restricted
            }

            PermissionStatus.Unsupported -> {
                PermissionOutcome.Unsupported
            }

            // A gateway that still reports "never asked" after a request did not ask; reporting
            // Denied is the conservative reading and never turns a non-answer into Granted.
            PermissionStatus.NotDetermined -> {
                PermissionOutcome.Denied
            }
        }

    /**
     * Worst-first aggregation for the batch form, so the outcome names the thing the host has to
     * deal with rather than whatever kind happened to be first: `Restricted` → permanent denial →
     * `Limited` → `Unsupported` → `Granted`. An empty batch is `Granted` ("nothing was denied").
     */
    private fun aggregateOf(
        kinds: List<PermissionKind>,
        statuses: Map<PermissionKind, PermissionStatus>,
    ): PermissionOutcome {
        if (kinds.isEmpty()) return PermissionOutcome.Granted
        val outcomes = kinds.map { outcomeOf(it, statuses.getValue(it)) }
        return when {
            PermissionOutcome.Restricted in outcomes -> PermissionOutcome.Restricted
            PermissionOutcome.PermanentlyDenied in outcomes -> PermissionOutcome.PermanentlyDenied
            PermissionOutcome.Denied in outcomes -> PermissionOutcome.Denied
            PermissionOutcome.Limited in outcomes -> PermissionOutcome.Limited
            PermissionOutcome.Unsupported in outcomes -> PermissionOutcome.Unsupported
            else -> PermissionOutcome.Granted
        }
    }

    /**
     * Single-flight around [PermissionGateway.request] for one kind: the first caller opens the
     * dialog and everyone else awaits that same result. A failing or cancelled request fails every
     * waiter with the same exception; none of them retries on its own.
     */
    private suspend fun requestCoalesced(kind: PermissionKind): PermissionOutcome {
        var claimed: CompletableDeferred<PermissionOutcome>? = null
        val shared =
            inFlightLock.withLock {
                inFlight[kind] ?: CompletableDeferred<PermissionOutcome>().also {
                    inFlight[kind] = it
                    claimed = it
                }
            }
        val mine = claimed ?: return shared.await()
        return try {
            val outcome = outcomeOf(kind, gateway.request(kind))
            shared.complete(outcome)
            outcome
        } catch (failure: Throwable) {
            shared.completeExceptionally(failure)
            throw failure
        } finally {
            // NonCancellable: a cancelled caller must still clear its own entry, otherwise every
            // later ensure() for this kind would join a deferred nobody will ever complete.
            withContext(NonCancellable) {
                inFlightLock.withLock { if (inFlight[kind] === shared) inFlight.remove(kind) }
            }
        }
    }
}
