package io.sanato.appkit.permissionkit

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PermissionCoordinator] against a scriptable fake gateway.
 *
 * The invariant under test throughout: `request` is called **only** when the decision allows it,
 * and exactly once per resolved kind — never for [PermissionAction.OpenSettings] (the case every
 * forked app got wrong: the dialog is gone, so the button does nothing visible) and never for
 * [PermissionAction.DoNothing].
 */
@OptIn(ExperimentalCoroutinesApi::class) // runCurrent(), to observe the mid-flight coalescing point.
class PermissionCoordinatorTest {
    // ── never request what the OS will not ask ─────────────────────────────────────────────────

    @Test
    fun permanentDenialOpensSettingsAndNeverRequests() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.DeniedPermanently
                    settingsOpens = true
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.OpenedSettings, coordinator.ensure(PermissionKind.Camera))

            assertEquals("request() must not be called for a permanently denied kind", 0, gateway.requestCount)
            assertEquals(1, gateway.settingsCount)
        }

    @Test
    fun permanentDenialReportsPermanentlyDeniedWhenSettingsCannotOpen() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.DeniedPermanently
                    settingsOpens = false
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.PermanentlyDenied, coordinator.ensure(PermissionKind.Camera))

            assertEquals(0, gateway.requestCount)
            assertEquals(1, gateway.settingsCount)
        }

    @Test
    fun denialTheOsWillNotAskAgainEndsAsPermanentlyDenied() =
        runTest {
            // Status is only "Denied"; the permanent part comes from canAskAgain (Android's
            // shouldShowRequestPermissionRationale, iOS's refused-for-good state).
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Notifications] = PermissionStatus.Denied
                    askAgain[PermissionKind.Notifications] = false
                    settingsOpens = false
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.PermanentlyDenied, coordinator.ensure(PermissionKind.Notifications))

            assertEquals(0, gateway.requestCount)
        }

    @Test
    fun grantedKindDoesNothingAtAll() =
        runTest {
            val gateway = FakeGateway().apply { statuses[PermissionKind.Photos] = PermissionStatus.Granted }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Granted, coordinator.ensure(PermissionKind.Photos))

            assertEquals(0, gateway.requestCount)
            assertEquals(0, gateway.settingsCount)
        }

    @Test
    fun limitedKindIsNotAskedAgainAndSurvivesAsLimited() =
        runTest {
            val gateway = FakeGateway().apply { statuses[PermissionKind.Photos] = PermissionStatus.Limited }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Limited, coordinator.ensure(PermissionKind.Photos))

            assertEquals(0, gateway.requestCount)
        }

    @Test
    fun restrictedAndUnsupportedNeverRequest() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.Restricted
                    statuses[PermissionKind.Tracking] = PermissionStatus.Unsupported
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Restricted, coordinator.ensure(PermissionKind.Camera))
            assertEquals(PermissionOutcome.Unsupported, coordinator.ensure(PermissionKind.Tracking))

            assertEquals(0, gateway.requestCount)
        }

    // ── request path ──────────────────────────────────────────────────────────────────────────

    @Test
    fun notDeterminedRequestsOnceAndTheReturnedStatusFlowsIntoTheOutcome() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Microphone] = PermissionStatus.NotDetermined
                    requestResult = PermissionStatus.Granted
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Granted, coordinator.ensure(PermissionKind.Microphone))

            assertEquals(1, gateway.requestCount)
            assertEquals(listOf(PermissionKind.Microphone), gateway.requestedKinds)
        }

    @Test
    fun askableDenialRequestsAndTheSecondAnswerDecides() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.Denied
                    askAgain[PermissionKind.Camera] = true
                    requestResult = PermissionStatus.Granted
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Granted, coordinator.ensure(PermissionKind.Camera))

            assertEquals(1, gateway.requestCount)
        }

    @Test
    fun denialThatBecomesPermanentDuringTheRequestEndsAsPermanentlyDenied() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.Denied
                    askAgain[PermissionKind.Camera] = true
                    requestResult = PermissionStatus.Denied
                    onRequest = { kind ->
                        // The user ticked "Don't ask again" and pressed Deny.
                        askAgain[kind] = false
                        statuses[kind] = PermissionStatus.Denied
                    }
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.PermanentlyDenied, coordinator.ensure(PermissionKind.Camera))

            assertEquals(1, gateway.requestCount)
        }

    @Test
    fun limitedResultIsNotCollapsedIntoGranted() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Photos] = PermissionStatus.NotDetermined
                    requestResult = PermissionStatus.Limited
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Limited, coordinator.ensure(PermissionKind.Photos))
        }

    @Test
    fun aGatewayThatStillSaysNotDeterminedAfterTheRequestIsReadAsDenied() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.NotDetermined
                    requestResult = PermissionStatus.NotDetermined
                    askAgain[PermissionKind.Camera] = true
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Denied, coordinator.ensure(PermissionKind.Camera))
        }

    @Test
    fun decisionExposesTheActionWithoutAsking() {
        val gateway =
            FakeGateway().apply {
                statuses[PermissionKind.Camera] = PermissionStatus.Denied
                askAgain[PermissionKind.Camera] = true
            }
        val coordinator = PermissionCoordinator(gateway)

        assertEquals(PermissionAction.ShowRationaleThenRequest, coordinator.decision(PermissionKind.Camera))
        assertEquals(0, gateway.requestCount)
    }

    @Test
    fun openSettingsIsPassedThrough() =
        runTest {
            val gateway = FakeGateway().apply { settingsOpens = true }
            assertTrue(PermissionCoordinator(gateway).openSettings())
            gateway.settingsOpens = false
            assertFalse(PermissionCoordinator(gateway).openSettings())
        }

    // ── batch form ───────────────────────────────────────────────────────────────────────────

    @Test
    fun batchOfAllGrantedIsDoNothing() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.Granted
                    statuses[PermissionKind.Microphone] = PermissionStatus.Limited
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(
                PermissionOutcome.Limited,
                coordinator.ensure(listOf(PermissionKind.Camera, PermissionKind.Microphone)),
            )
            assertEquals(0, gateway.requestCount)
        }

    @Test
    fun batchRequestsOnlyTheNotDeterminedKind() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.Granted
                    statuses[PermissionKind.Microphone] = PermissionStatus.NotDetermined
                    requestResult = PermissionStatus.Granted
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(
                PermissionOutcome.Granted,
                coordinator.ensure(listOf(PermissionKind.Camera, PermissionKind.Microphone)),
            )
            assertEquals(1, gateway.requestCount)
            assertEquals(listOf(PermissionKind.Microphone), gateway.requestedKinds)
        }

    @Test
    fun batchWithAPermanentDenialStillAsksTheKindThatCanBeAsked() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.DeniedPermanently
                    statuses[PermissionKind.Microphone] = PermissionStatus.NotDetermined
                    requestResult = PermissionStatus.Granted
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(
                PermissionOutcome.Granted,
                coordinator.ensure(listOf(PermissionKind.Camera, PermissionKind.Microphone)),
            )
            assertEquals(listOf(PermissionKind.Microphone), gateway.requestedKinds)
        }

    @Test
    fun batchOfOnlyPermanentlyDeniedKindsOpensSettingsWithoutRequesting() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.DeniedPermanently
                    statuses[PermissionKind.Microphone] = PermissionStatus.DeniedPermanently
                    settingsOpens = true
                }
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(
                PermissionOutcome.OpenedSettings,
                coordinator.ensure(listOf(PermissionKind.Camera, PermissionKind.Microphone)),
            )
            assertEquals(0, gateway.requestCount)
            assertEquals(1, gateway.settingsCount)
        }

    @Test
    fun batchWithTwoUnaskedKindsAsksExactlyOne() =
        runTest {
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.NotDetermined
                    statuses[PermissionKind.Microphone] = PermissionStatus.NotDetermined
                    requestResult = PermissionStatus.Granted
                }
            val coordinator = PermissionCoordinator(gateway)

            coordinator.ensure(listOf(PermissionKind.Camera, PermissionKind.Microphone))

            assertEquals("one dialog at most per batch call", 1, gateway.requestCount)
            assertEquals(listOf(PermissionKind.Camera), gateway.requestedKinds)
        }

    @Test
    fun emptyBatchIsGrantedAndAsksNothing() =
        runTest {
            val gateway = FakeGateway()
            val coordinator = PermissionCoordinator(gateway)

            assertEquals(PermissionOutcome.Granted, coordinator.ensure(emptyList()))

            assertEquals(0, gateway.requestCount)
            assertEquals(0, gateway.settingsCount)
        }

    @Test
    fun batchAggregateNamesTheWorstBlockingOutcome() =
        runTest {
            val restricted =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.Granted
                    statuses[PermissionKind.Microphone] = PermissionStatus.Restricted
                }
            assertEquals(
                PermissionOutcome.Restricted,
                PermissionCoordinator(restricted).ensure(listOf(PermissionKind.Camera, PermissionKind.Microphone)),
            )

            val unsupported =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.Granted
                    statuses[PermissionKind.Tracking] = PermissionStatus.Unsupported
                }
            assertEquals(
                PermissionOutcome.Unsupported,
                PermissionCoordinator(unsupported).ensure(listOf(PermissionKind.Camera, PermissionKind.Tracking)),
            )
        }

    // ── single-flight ────────────────────────────────────────────────────────────────────────

    @Test
    fun concurrentEnsuresForTheSameKindShareOneRequest() =
        runTest {
            val gate = CompletableDeferred<Unit>()
            val gateway =
                FakeGateway().apply {
                    statuses[PermissionKind.Camera] = PermissionStatus.NotDetermined
                    requestResult = PermissionStatus.Denied
                    askAgain[PermissionKind.Camera] = true
                    requestGate = gate
                }
            val coordinator = PermissionCoordinator(gateway)

            val first = async { coordinator.ensure(PermissionKind.Camera) }
            val second = async { coordinator.ensure(PermissionKind.Camera) }
            runCurrent()

            // Both callers are past the decision and into request(); only one may drive the dialog.
            assertEquals("a re-entered button must not stack a second dialog", 1, gateway.requestCount)

            gate.complete(Unit)

            assertEquals(PermissionOutcome.Denied, first.await())
            assertEquals(
                "the second caller joins the first request's outcome",
                PermissionOutcome.Denied,
                second.await(),
            )
            assertEquals(1, gateway.requestCount)
            assertEquals(listOf(PermissionKind.Camera), gateway.requestedKinds)
        }

    @Test
    fun aFailedRequestFailsEveryWaiterAndClearsTheInFlightSlot() =
        runTest {
            val gate = CompletableDeferred<Unit>()
            var failNext = true
            val gateway =
                object : PermissionGateway {
                    override fun status(kind: PermissionKind): PermissionStatus = PermissionStatus.NotDetermined

                    override fun canAskAgain(kind: PermissionKind): Boolean = true

                    override suspend fun openSettings(): Boolean = false

                    override suspend fun request(kind: PermissionKind): PermissionStatus {
                        gate.await()
                        if (failNext) {
                            failNext = false
                            throw IllegalStateException("activity gone")
                        }
                        return PermissionStatus.Granted
                    }
                }
            val coordinator = PermissionCoordinator(gateway)

            val first = async { runCatching { coordinator.ensure(PermissionKind.Camera) } }
            val second = async { runCatching { coordinator.ensure(PermissionKind.Camera) } }
            runCurrent()
            gate.complete(Unit)

            assertTrue(first.await().isFailure)
            assertTrue("the joiner fails with the same exception", second.await().isFailure)
            // The slot was cleared, so the next call starts a fresh request instead of joining a
            // deferred that will never complete.
            assertEquals(PermissionOutcome.Granted, coordinator.ensure(PermissionKind.Camera))
        }

    private class FakeGateway : PermissionGateway {
        val statuses = mutableMapOf<PermissionKind, PermissionStatus>()
        val askAgain = mutableMapOf<PermissionKind, Boolean>()

        var requestResult: PermissionStatus = PermissionStatus.Granted
        var settingsOpens: Boolean = true
        var onRequest: (PermissionKind) -> Unit = {}
        var requestGate: CompletableDeferred<Unit>? = null

        var requestCount: Int = 0
            private set
        var settingsCount: Int = 0
            private set

        val requestedKinds = mutableListOf<PermissionKind>()

        override fun status(kind: PermissionKind): PermissionStatus = statuses[kind] ?: PermissionStatus.NotDetermined

        override fun canAskAgain(kind: PermissionKind): Boolean = askAgain[kind] ?: false

        override suspend fun request(kind: PermissionKind): PermissionStatus {
            requestCount++
            requestedKinds += kind
            requestGate?.await()
            onRequest(kind)
            return requestResult
        }

        override suspend fun openSettings(): Boolean {
            settingsCount++
            return settingsOpens
        }
    }
}
