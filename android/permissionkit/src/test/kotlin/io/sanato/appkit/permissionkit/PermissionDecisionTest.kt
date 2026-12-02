package io.sanato.appkit.permissionkit

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The decision table. Every row of [PermissionDecision.decide]'s KDoc is asserted here for every
 * [PermissionKind], plus the batch precedence of [PermissionDecision.plan]; a rule change that is
 * not reflected in this file is a red test, not a silent behaviour change.
 */
class PermissionDecisionTest {
    private val noKindsWantToAsk = { _: PermissionKind -> false }

    // ── decide: one assertion per (status, canAskAgain) row ────────────────────────────────────

    @Test
    fun decideMatrix() {
        val expected =
            mapOf(
                (PermissionStatus.NotDetermined to true) to PermissionAction.Request,
                (PermissionStatus.NotDetermined to false) to PermissionAction.Request,
                (PermissionStatus.Granted to true) to PermissionAction.DoNothing,
                (PermissionStatus.Granted to false) to PermissionAction.DoNothing,
                (PermissionStatus.Limited to true) to PermissionAction.DoNothing,
                (PermissionStatus.Limited to false) to PermissionAction.DoNothing,
                (PermissionStatus.Denied to true) to PermissionAction.ShowRationaleThenRequest,
                (PermissionStatus.Denied to false) to PermissionAction.OpenSettings,
                (PermissionStatus.DeniedPermanently to true) to PermissionAction.OpenSettings,
                (PermissionStatus.DeniedPermanently to false) to PermissionAction.OpenSettings,
                (PermissionStatus.Restricted to true) to PermissionAction.DoNothing,
                (PermissionStatus.Restricted to false) to PermissionAction.DoNothing,
                (PermissionStatus.Unsupported to true) to PermissionAction.DoNothing,
                (PermissionStatus.Unsupported to false) to PermissionAction.DoNothing,
            )
        // Guards the table itself: a new PermissionStatus must extend it instead of being absent.
        assertEquals(PermissionStatus.entries.size * 2, expected.size)

        for (kind in PermissionKind.entries) {
            for ((input, action) in expected) {
                val (status, canAskAgain) = input
                assertEquals(
                    "$kind / $status / canAskAgain=$canAskAgain",
                    action,
                    PermissionDecision.decide(kind, status, canAskAgain),
                )
            }
        }
    }

    @Test
    fun restrictedAndUnsupportedNeverProduceARequest() {
        for (kind in PermissionKind.entries) {
            for (canAskAgain in listOf(true, false)) {
                for (status in listOf(PermissionStatus.Restricted, PermissionStatus.Unsupported)) {
                    val action = PermissionDecision.decide(kind, status, canAskAgain)
                    assertEquals(
                        "$kind / $status must not ask (canAskAgain=$canAskAgain)",
                        PermissionAction.DoNothing,
                        action,
                    )
                }
            }
        }
    }

    @Test
    fun deniedIsTheOnlyStatusThatReadsCanAskAgain() {
        // Same status, opposite flag, identical answer for everything except Denied: this is what
        // makes the (status, canAskAgain) split safe for callers that pass a wrong flag elsewhere.
        for (kind in PermissionKind.entries) {
            for (status in PermissionStatus.entries) {
                if (status == PermissionStatus.Denied) continue
                assertEquals(
                    "$kind / $status must ignore canAskAgain",
                    PermissionDecision.decide(kind, status, canAskAgain = true),
                    PermissionDecision.decide(kind, status, canAskAgain = false),
                )
            }
        }
    }

    // ── plan: precedence table ────────────────────────────────────────────────────────────────

    @Test
    fun planOfNothingIsDoNothing() {
        assertEquals(
            PermissionAction.DoNothing,
            PermissionDecision.plan(emptyList(), emptyMap(), noKindsWantToAsk),
        )
    }

    @Test
    fun planOfAllGrantedIsDoNothing() {
        val statuses =
            mapOf(
                PermissionKind.Camera to PermissionStatus.Granted,
                PermissionKind.Microphone to PermissionStatus.Limited,
            )
        assertEquals(
            PermissionAction.DoNothing,
            PermissionDecision.plan(
                listOf(PermissionKind.Camera, PermissionKind.Microphone),
                statuses,
                noKindsWantToAsk,
            ),
        )
    }

    @Test
    fun planOfOneNotDeterminedAmongGrantedIsRequest() {
        val statuses =
            mapOf(
                PermissionKind.Camera to PermissionStatus.Granted,
                PermissionKind.Microphone to PermissionStatus.NotDetermined,
            )
        assertEquals(
            PermissionAction.Request,
            PermissionDecision.plan(
                listOf(PermissionKind.Camera, PermissionKind.Microphone),
                statuses,
                noKindsWantToAsk,
            ),
        )
    }

    @Test
    fun planOfAskableDenialIsShowRationaleThenRequest() {
        val statuses = mapOf(PermissionKind.Camera to PermissionStatus.Denied)
        assertEquals(
            PermissionAction.ShowRationaleThenRequest,
            PermissionDecision.plan(listOf(PermissionKind.Camera), statuses) { it == PermissionKind.Camera },
        )
    }

    @Test
    fun planPrefersAskableKindOverPermanentlyDeniedOne() {
        // Camera is gone for good, but the microphone can still be asked for: asking wins, and
        // blocking the feature on the camera would be wrong.
        val statuses =
            mapOf(
                PermissionKind.Camera to PermissionStatus.DeniedPermanently,
                PermissionKind.Microphone to PermissionStatus.NotDetermined,
            )
        assertEquals(
            PermissionAction.Request,
            PermissionDecision.plan(
                listOf(PermissionKind.Camera, PermissionKind.Microphone),
                statuses,
                noKindsWantToAsk,
            ),
        )
    }

    @Test
    fun planOfOnlyPermanentlyDeniedIsOpenSettings() {
        val statuses =
            mapOf(
                PermissionKind.Camera to PermissionStatus.DeniedPermanently,
                PermissionKind.Microphone to PermissionStatus.Denied,
            )
        assertEquals(
            PermissionAction.OpenSettings,
            PermissionDecision.plan(
                listOf(PermissionKind.Camera, PermissionKind.Microphone),
                statuses,
                noKindsWantToAsk,
            ),
        )
    }

    @Test
    fun planOfRestrictedAndUnsupportedIsDoNothing() {
        val statuses =
            mapOf(
                PermissionKind.Camera to PermissionStatus.Restricted,
                PermissionKind.Tracking to PermissionStatus.Unsupported,
            )
        assertEquals(
            PermissionAction.DoNothing,
            PermissionDecision.plan(listOf(PermissionKind.Camera, PermissionKind.Tracking), statuses, noKindsWantToAsk),
        )
    }

    @Test
    fun planRequestsWhenAnAskableKindSitsNextToARestrictedOne() {
        val statuses =
            mapOf(
                PermissionKind.Camera to PermissionStatus.Restricted,
                PermissionKind.Microphone to PermissionStatus.NotDetermined,
            )
        assertEquals(
            PermissionAction.Request,
            PermissionDecision.plan(
                listOf(PermissionKind.Camera, PermissionKind.Microphone),
                statuses,
                noKindsWantToAsk,
            ),
        )
    }

    @Test
    fun planTakesTheFirstRequestableKindInOrder() {
        val statuses =
            mapOf(
                PermissionKind.Camera to PermissionStatus.Denied,
                PermissionKind.Microphone to PermissionStatus.NotDetermined,
            )
        val askable = { kind: PermissionKind -> kind == PermissionKind.Camera }
        // Camera comes first and is requestable, so it — not the plain NotDetermined microphone —
        // decides the action: hosts pass kinds in priority order.
        assertEquals(
            PermissionAction.ShowRationaleThenRequest,
            PermissionDecision.plan(listOf(PermissionKind.Camera, PermissionKind.Microphone), statuses, askable),
        )
        assertEquals(
            PermissionAction.Request,
            PermissionDecision.plan(listOf(PermissionKind.Microphone, PermissionKind.Camera), statuses, askable),
        )
    }

    @Test
    fun planTreatsAMissingStatusAsNotDetermined() {
        assertEquals(
            PermissionAction.Request,
            PermissionDecision.plan(listOf(PermissionKind.Camera), emptyMap(), noKindsWantToAsk),
        )
    }

    @Test
    fun planIgnoresDuplicateKinds() {
        val statuses = mapOf(PermissionKind.Camera to PermissionStatus.Granted)
        assertEquals(
            PermissionAction.DoNothing,
            PermissionDecision.plan(listOf(PermissionKind.Camera, PermissionKind.Camera), statuses, noKindsWantToAsk),
        )
    }
}
