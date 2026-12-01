import Foundation
import XCTest

@testable import AppKitUpdateChecker

/// The two pieces of state the checker remembers between launches: "this build was skipped" and "an
/// automatic check already ran today". Both are stored (not just in memory), so both have a persisted
/// contract, and both are the place where a single bad value can silence update prompts forever.
final class SkippedVersionContractTests: XCTestCase {
    // MARK: - "skip this version" means this version and older

    func testSkippedBuildAndEveryOlderBuildAreSuppressed() async throws {
        let store = InMemorySkippedVersionStore()
        makeChecker(data: try UpdatePayload.json(["versionCode": 43]), skippedVersionStore: store)
            .skipVersion(43)

        // The skipped build itself.
        guard case .upToDate = await makeChecker(
            data: try UpdatePayload.json(["versionCode": 43]), skippedVersionStore: store
        ).check() else {
            return XCTFail("the skipped build must not prompt")
        }

        // An older build the user can no longer see anyway (server rollback).
        guard case .upToDate = await makeChecker(
            data: try UpdatePayload.json(["versionCode": 42]), skippedVersionStore: store
        ).check() else {
            return XCTFail("a build older than the skipped one must not prompt")
        }
    }

    func testStrictlyNewerBuildPromptsAgain() async throws {
        // "Skip" is not "stop checking": the next release must be offered.
        let store = InMemorySkippedVersionStore(skippedVersionCode: 43)

        let result = await makeChecker(
            data: try UpdatePayload.json(["versionCode": 44]), skippedVersionStore: store
        ).check()

        guard case let .available(info) = result else {
            return XCTFail("a strictly newer build must prompt again, got \(result)")
        }
        XCTAssertEqual(info.versionCode, 44)
    }

    func testSkipValueRoundTripsThroughTheInjectedStore() throws {
        let store = InMemorySkippedVersionStore()
        let checker = makeChecker(data: try UpdatePayload.json(), skippedVersionStore: store)

        XCTAssertNil(checker.skippedVersionCode)
        checker.skipVersion(43)

        XCTAssertEqual(store.skippedVersionCode, 43)
        XCTAssertEqual(checker.skippedVersionCode, 43, "the checker must read the store, not a copy")
    }

    func testALaterSkipReplacesTheEarlierOne() async throws {
        let store = InMemorySkippedVersionStore()
        let checker = makeChecker(data: try UpdatePayload.json(), skippedVersionStore: store)
        checker.skipVersion(43)
        checker.skipVersion(50)

        XCTAssertEqual(store.skippedVersionCode, 50)
        // 46 was suppressed by the 50 high-water mark, ...
        guard case .upToDate = await makeChecker(
            data: try UpdatePayload.json(["versionCode": 46]), skippedVersionStore: store
        ).check() else {
            return XCTFail("skipping 50 also skips 46: the stored value is a high-water mark")
        }
        // ...and 51 is not.
        guard case .available = await makeChecker(
            data: try UpdatePayload.json(["versionCode": 51]), skippedVersionStore: store
        ).check() else {
            return XCTFail("a build above the high-water mark must prompt")
        }
    }

    // MARK: - Regression: a non-positive skip value used to silence everything

    /// **Regression test for a real bug.** `isSkipped` negated `isNewer(remote:current:)`, and that
    /// function answers `false` for an unusable (non-positive) number — so a stored skip of `0` turned
    /// *every* check into `.upToDate`, permanently. Nothing in the module could clear it, so a single
    /// bad persisted value ("Later" on a `versionCode: 0` payload, or a migrated legacy key) meant the
    /// user never saw another update prompt.
    func testAStoredZeroSkipValueDoesNotSilenceEveryUpdate() async throws {
        let store = InMemorySkippedVersionStore(skippedVersionCode: 0)

        let result = await makeChecker(
            data: try UpdatePayload.json(["versionCode": 43]), skippedVersionStore: store
        ).check()

        guard case .available = result else {
            return XCTFail("a stored 0 is 'no usable skip', not 'skip everything', got \(result)")
        }
    }

    func testAStoredNegativeSkipValueDoesNotSilenceEveryUpdate() async throws {
        let store = InMemorySkippedVersionStore(skippedVersionCode: -1)

        let result = await makeChecker(
            data: try UpdatePayload.json(["versionCode": 43]), skippedVersionStore: store
        ).check()

        guard case .available = result else {
            return XCTFail("a stored -1 must not suppress the update, got \(result)")
        }
    }

    func testSkippingANonPositiveBuildNumberIsANoOp() throws {
        // The write side of the same bug: the store must never be poisoned in the first place.
        let store = InMemorySkippedVersionStore()
        let checker = makeChecker(data: try UpdatePayload.json(), skippedVersionStore: store)

        checker.skipVersion(0)
        XCTAssertNil(store.skippedVersionCode, "0 means 'unknown build', which is not a version to skip")

        checker.skipVersion(-3)
        XCTAssertNil(store.skippedVersionCode)

        checker.skipVersion(43)
        XCTAssertEqual(store.skippedVersionCode, 43, "a real build number must still be recorded")
    }

    // MARK: - The persisted store

    func testUserDefaultsStoreDistinguishesNeverSkippedFromZero() {
        // The whole bug above starts here: an unset key must read back as `nil`, never as `0`.
        let name = "io.sanato.appkit.tests.skip.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }
        let store = UserDefaultsSkippedVersionStore(defaults: suite, key: "skipped")

        XCTAssertNil(store.skippedVersionCode)

        store.skippedVersionCode = 43
        XCTAssertEqual(store.skippedVersionCode, 43)
        XCTAssertEqual(UserDefaultsSkippedVersionStore(defaults: suite, key: "skipped").skippedVersionCode, 43,
                       "the value must survive a new store instance (i.e. the next launch)")

        store.skippedVersionCode = nil
        XCTAssertNil(store.skippedVersionCode)
    }
}

/// At most one *automatic* check per local calendar day — encoded as a `yyyy-MM-dd` key, not as a
/// duration. Two consequences are the reason for the shape: opening the app at 23:59 and at 00:01 must
/// check twice, and a clock that moves backwards must not lock checks out for a day.
///
/// The rule gates the *automatic* check only. A user tapping "Check for updates" must run regardless —
/// `check()` therefore never consults the policy.
final class AutoCheckThrottleContractTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "io.sanato.appkit.tests.autocheck.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// A gregorian calendar pinned to a fixed zone, so the day keys don't depend on the machine.
    private func calendar(_ identifier: String = "Asia/Shanghai") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier)!
        return calendar
    }

    private func date(
        _ year: Int, _ month: Int, _ day: Int,
        hour: Int = 12, minute: Int = 0,
        in timeZone: String = "Asia/Shanghai"
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone)!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return calendar.date(from: components)!
    }

    // MARK: - The manual check is never throttled

    func testAManualCheckRunsEvenAfterTodaysAutomaticCheck() async throws {
        let store = InMemoryAutoCheckStore()
        let budget = AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7) })
        let checker = makeChecker(data: try UpdatePayload.json(["versionCode": 43]), autoCheckPolicy: budget)

        checker.markAutoChecked()

        XCTAssertFalse(checker.shouldAutoCheck(), "the automatic budget for today is spent")
        guard case .available = await checker.check() else {
            return XCTFail("a user-initiated check must never be gated by the auto-check budget")
        }
    }

    func testCheckDoesNotConsumeTheAutoCheckBudgetOnItsOwn() async throws {
        // The host decides which kind of check it is running; `check()` must not silently mark itself
        // as "the automatic one" (that would let an app's own launch check swallow the day's budget
        // for a host that intended a manual check).
        let store = InMemoryAutoCheckStore()
        let budget = AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7) })
        let checker = makeChecker(data: try UpdatePayload.json(), autoCheckPolicy: budget)

        _ = await checker.check()

        XCTAssertNil(store.lastAutoCheckDay)
        XCTAssertTrue(checker.shouldAutoCheck())
    }

    func testAFailedAutomaticCheckStillHasToBeMarked() async {
        // Documented rule: the host marks the check as done regardless of the outcome, otherwise an
        // offline launch retries (and fails) on every single launch.
        let store = InMemoryAutoCheckStore()
        let budget = AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7) })
        let checker = makeChecker(
            data: Data(),
            autoCheckPolicy: budget,
            fetcher: CannedConfigFetcher(error: UpdateCheckerError.fetchFailed("offline"))
        )

        guard case .error = await checker.check() else {
            return XCTFail("the fetcher is offline")
        }
        checker.markAutoChecked()

        XCTAssertFalse(checker.shouldAutoCheck(), "a failed check must still spend the day's budget")
        XCTAssertEqual(store.lastAutoCheckDay, "2026-03-07")
    }

    // MARK: - The day key

    func testMarkingTwiceOnTheSameDayIsIdempotent() {
        let store = InMemoryAutoCheckStore()
        let morning = AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7, hour: 9) })
        let evening = AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7, hour: 21) })

        morning.markChecked()
        let firstKey = store.lastAutoCheckDay
        evening.markChecked()

        XCTAssertEqual(store.lastAutoCheckDay, firstKey)
        XCTAssertEqual(firstKey, "2026-03-07")
        XCTAssertFalse(evening.shouldAutoCheck())
    }

    func testTheExplicitInstantOverridesTheInjectedClock() {
        let store = InMemoryAutoCheckStore()
        let policy = AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7) })

        policy.markChecked(now: self.date(2026, 3, 6))
        XCTAssertEqual(store.lastAutoCheckDay, "2026-03-06", "the explicit instant wins over `now`")
        XCTAssertTrue(policy.shouldAutoCheck(), "the injected clock still says 2026-03-07")
        XCTAssertFalse(policy.shouldAutoCheck(now: self.date(2026, 3, 6)))
    }

    func testCrossingLocalMidnightAllowsAnotherCheck() {
        let store = InMemoryAutoCheckStore()
        AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7, hour: 23, minute: 59) })
            .markChecked()

        // The same key must still be "yesterday" one day later, not "an hour ago".
        XCTAssertEqual(store.lastAutoCheckDay, "2026-03-07")
        XCTAssertFalse(AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7, hour: 23, minute: 59) }).shouldAutoCheck())
        XCTAssertTrue(AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 8, hour: 0, minute: 1) }).shouldAutoCheck())
    }

    func testAClockMovedBackwardsDoesNotLockChecksOut() {
        // Trade-off, accepted on both platforms: the key is a different day, so the check is allowed.
        // The alternative (both dates need a timestamp and an ordering rule) mutates the stored format.
        let store = InMemoryAutoCheckStore()
        AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 8) }).markChecked()

        XCTAssertTrue(AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2026, 3, 7) }).shouldAutoCheck())
        XCTAssertTrue(AutoCheckPolicy(store: store, calendar: calendar(), now: { self.date(2025, 3, 8) }).shouldAutoCheck())
    }

    func testTheKeyFollowsTheLocalDaySoAnotherTimeZoneIsAnotherDay() {
        // Same instant, two time zones: "today" is a local notion, which is exactly what a daily check
        // should follow (a traveller gets a check after crossing the date line, and that is fine).
        let store = InMemoryAutoCheckStore()
        let instant = date(2026, 3, 7, hour: 20, in: "UTC")

        AutoCheckPolicy(store: store, calendar: calendar("UTC"), now: { instant }).markChecked()
        XCTAssertEqual(store.lastAutoCheckDay, "2026-03-07")

        let pacificKiritimati = AutoCheckPolicy(store: store, calendar: calendar("Pacific/Kiritimati"), now: { instant })
        XCTAssertEqual(pacificKiritimati.dayKey(for: instant), "2026-03-08")
        XCTAssertTrue(pacificKiritimati.shouldAutoCheck())
    }

    func testDayKeyIsZeroPaddedInBothDirections() {
        let policy = AutoCheckPolicy(store: InMemoryAutoCheckStore(), calendar: calendar("UTC"))
        XCTAssertEqual(policy.dayKey(for: date(2026, 1, 5, in: "UTC")), "2026-01-05")
        XCTAssertEqual(policy.dayKey(for: date(2026, 12, 31, hour: 23, minute: 59, in: "UTC")), "2026-12-31")
    }

    // MARK: - The persisted store

    func testUserDefaultsStoreRoundTripsTheDayKey() {
        let store = UserDefaultsAutoCheckStore(defaults: defaults)
        XCTAssertNil(store.lastAutoCheckDay, "never checked must read back as nil, not as a day")

        store.lastAutoCheckDay = "2026-03-07"
        XCTAssertEqual(UserDefaultsAutoCheckStore(defaults: defaults).lastAutoCheckDay, "2026-03-07")

        store.lastAutoCheckDay = nil
        XCTAssertNil(store.lastAutoCheckDay)
    }

    func testTheThrottleSurvivesANewPolicyInstance() {
        // The real scenario: a fresh process, a fresh `AutoCheckPolicy`, the same defaults.
        let first = AutoCheckPolicy(
            store: UserDefaultsAutoCheckStore(defaults: defaults),
            calendar: calendar(),
            now: { self.date(2026, 3, 7, hour: 8) }
        )
        XCTAssertTrue(first.shouldAutoCheck())
        first.markChecked()

        let second = AutoCheckPolicy(
            store: UserDefaultsAutoCheckStore(defaults: defaults),
            calendar: calendar(),
            now: { self.date(2026, 3, 7, hour: 18) }
        )
        XCTAssertFalse(second.shouldAutoCheck(), "the once-a-day rule must survive a relaunch")
    }
}
