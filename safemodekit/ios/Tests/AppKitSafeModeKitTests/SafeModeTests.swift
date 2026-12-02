import XCTest
@testable import AppKitSafeModeKit

final class SafeModeLockStateTests: XCTestCase {
    private var now = 0
    private var grace = 0

    private func makeState() -> SafeModeLockState {
        SafeModeLockState(graceMillis: { [unowned self] in self.grace }, now: { [unowned self] in self.now })
    }

    func testStartsLockedSoColdStartShowsTheDecoy() {
        XCTAssertTrue(makeState().isLocked)
    }

    func testLeavingForegroundLocksImmediatelyWithNoGracePeriod() {
        let state = makeState()
        state.unlock()
        XCTAssertFalse(state.isLocked)

        now = 1_000
        XCTAssertTrue(state.onAppBackgrounded())
        XCTAssertTrue(state.isLocked)
    }

    func testGracePeriodDefersTheDecisionToTheReturn() {
        grace = 5_000
        let state = makeState()
        state.unlock()

        now = 1_000
        XCTAssertFalse(state.onAppBackgrounded(), "within grace the app must not lock on the way out")
        XCTAssertFalse(state.isLocked)

        now = 2_000
        XCTAssertFalse(state.onAppForegrounded(), "returning inside the grace period stays unlocked")
        XCTAssertFalse(state.isLocked)
    }

    func testReturningAfterGracePeriodLocks() {
        grace = 5_000
        let state = makeState()
        state.unlock()

        now = 1_000
        _ = state.onAppBackgrounded()
        now = 7_000
        XCTAssertTrue(state.onAppForegrounded())
        XCTAssertTrue(state.isLocked)
    }

    func testExternalTripWithinArmWindowIsNotBackgrounding() {
        let state = makeState()
        state.unlock()

        now = 1_000
        state.allowExternalTrip()
        now = 1_100 // left within the arm window
        XCTAssertFalse(state.onAppBackgrounded())
        XCTAssertFalse(state.isLocked)
    }

    func testAuthenticationIsNotBackgrounding() {
        let state = makeState()
        state.unlock()
        state.beginAuthentication()

        now = 60_000 // user sat on the credential sheet for a minute
        XCTAssertFalse(state.onAppBackgrounded())
        state.endAuthentication()
        XCTAssertFalse(state.isLocked)
    }

    func testScreenOffLocksImmediately() {
        let state = makeState()
        state.unlock()
        XCTAssertTrue(state.onScreenOff(lockImmediately: true))
        XCTAssertTrue(state.isLocked)
    }

    func testKeepAlivePostponesTheLockUntilItEnds() {
        grace = 0
        let state = makeState()
        state.unlock()

        now = 1_000
        state.postponeBackground() // keep-alive: don't lock yet
        XCTAssertFalse(state.isLocked)

        now = 5_000
        XCTAssertTrue(state.onKeepAliveEnded(), "once keep-alive ends the app must lock")
        XCTAssertTrue(state.isLocked)
    }

    func testReturningDuringKeepAliveCancelsThePendingLock() {
        let state = makeState()
        state.unlock()

        now = 1_000
        state.postponeBackground()
        state.cancelPostponedBackground()
        now = 9_000
        XCTAssertFalse(state.onKeepAliveEnded(), "nothing was left behind, so nothing to lock for")
        XCTAssertFalse(state.isLocked)
    }

    func testLockNowInvalidatesEverything() {
        grace = 60_000
        let state = makeState()
        state.unlock()
        state.allowExternalTrip()
        XCTAssertTrue(state.lockNow())
        XCTAssertFalse(state.lockNow(), "already locked → no transition")
        XCTAssertTrue(state.isLocked)
    }
}

final class HoldToUnlockDetectorTests: XCTestCase {
    func testHoldShorterThanRequiredDoesNotUnlock() {
        var detector = HoldToUnlockDetector(requiredMillis: 1_500)
        XCTAssertTrue(detector.begin(at: 0))
        XCTAssertFalse(detector.update(at: 1_000))
        detector.cancel()
        XCTAssertFalse(detector.update(at: 2_000))
    }

    func testHoldMeetingTheDurationUnlocksExactlyOnce() {
        var detector = HoldToUnlockDetector(requiredMillis: 1_500)
        XCTAssertTrue(detector.begin(at: 0))
        XCTAssertTrue(detector.update(at: 1_500))
        XCTAssertFalse(detector.update(at: 3_000), "one unlock per gesture")
    }

    func testSecondBeginDuringAGestureIsRejected() {
        var detector = HoldToUnlockDetector()
        XCTAssertTrue(detector.begin(at: 0))
        XCTAssertFalse(detector.begin(at: 10))
    }

    func testProgressIsClamped() {
        var detector = HoldToUnlockDetector(requiredMillis: 1_000)
        _ = detector.begin(at: 100)
        XCTAssertEqual(detector.progress(at: 100), 0, accuracy: 0.001)
        XCTAssertEqual(detector.progress(at: 600), 0.5, accuracy: 0.001)
        XCTAssertEqual(detector.progress(at: 5_000), 1, accuracy: 0.001)
    }
}

/// `SafeMode` became `@MainActor` in the Swift 6 migration (it drives `UIViewController`
/// presentation and reads `UIApplication` state), so exercising it from a test needs the same
/// isolation. The two pure-logic suites above stay unisolated on purpose — they are the ones
/// that must keep working off the main actor.
@MainActor
final class SafeModeControllerTests: XCTestCase {
    func testEnableShowsDecoyAndUnlockShowsRealContent() async {
        let presenter = RecordingSafeModeScenePresenter()
        let settings = InMemorySafeModeSettingsStore()
        let safeMode = SafeMode(settings: settings)
        safeMode.install(presenter: presenter, authenticator: AlwaysSucceedingAuthenticator())

        safeMode.isEnabled = true
        XCTAssertTrue(presenter.isShowingDecoy)

        let unlocked = await safeMode.requestUnlock()
        XCTAssertTrue(unlocked)
        XCTAssertFalse(presenter.isShowingDecoy)
        XCTAssertEqual(presenter.recorded, ["showDecoy https://m.baidu.com", "showRealContent"])
    }

    func testDisabledSafeModeShortCircuitsUnlock() async {
        let safeMode = SafeMode(settings: InMemorySafeModeSettingsStore())
        safeMode.install(
            presenter: RecordingSafeModeScenePresenter(),
            authenticator: AlwaysSucceedingAuthenticator()
        )
        let unlocked = await safeMode.requestUnlock()
        XCTAssertTrue(unlocked, "no lock when the feature is off")
    }

    func testFailedAuthenticationStaysLocked() async {
        let presenter = RecordingSafeModeScenePresenter()
        let safeMode = SafeMode(settings: InMemorySafeModeSettingsStore())
        safeMode.install(presenter: presenter, authenticator: AlwaysFailingAuthenticator())
        safeMode.isEnabled = true

        let unlocked = await safeMode.requestUnlock()
        XCTAssertFalse(unlocked)
        XCTAssertTrue(safeMode.isLocked)
        XCTAssertTrue(presenter.isShowingDecoy)
    }

    func testSettingsOverrideTheConfigDefaults() {
        let settings = InMemorySafeModeSettingsStore()
        settings.holdDurationMillis = 2_000
        let safeMode = SafeMode(settings: settings, config: SafeModeConfig(holdDurationMillis: 500))
        XCTAssertEqual(safeMode.holdDurationMillis, 2_000)
        XCTAssertEqual(SafeModeConfig().holdDurationMillis, SafeModeDefaults.holdDurationMillis)
    }

    func testExplanationMentionsTheHoldDuration() {
        let safeMode = SafeMode(settings: InMemorySafeModeSettingsStore())
        safeMode.holdDurationMillis = 2_000
        XCTAssertTrue(safeMode.enableExplanation.contains("2.0s"))
    }
}

private final class AlwaysFailingAuthenticator: SafeModeAuthenticator {
    var canAuthenticate: Bool { true }
    func authenticate(reason: String) async -> SafeModeAuthResult { .failed("nope") }
}
