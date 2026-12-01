import XCTest

@testable import AppKitUpdateChecker

/// The once-a-day rule. The interesting cases are the two edges Android's
/// `UpdateCheckPrefsTest` also pins: before/after local midnight, and a clock that moves
/// backwards (which must not lock checks out for good).
final class AutoCheckPolicyTests: XCTestCase {
    private func policy(
        store: InMemoryAutoCheckStore,
        now: Date
    ) -> AutoCheckPolicy {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return AutoCheckPolicy(store: store, calendar: calendar, now: { now })
    }

    /// 2026-03-07 23:59:00 in Asia/Shanghai.
    private let lateNight = Date(timeIntervalSince1970: 1_772_899_140)
    /// 2026-03-08 00:01:00 in Asia/Shanghai — two minutes later, next calendar day.
    private let afterMidnight = Date(timeIntervalSince1970: 1_772_899_260)

    func testFirstEverCheckIsAllowed() {
        let store = InMemoryAutoCheckStore()
        XCTAssertTrue(policy(store: store, now: lateNight).shouldAutoCheck())
    }

    func testSecondCheckOnTheSameDayIsThrottled() {
        let store = InMemoryAutoCheckStore()
        let subject = policy(store: store, now: lateNight)
        subject.markChecked()
        XCTAssertFalse(subject.shouldAutoCheck())
    }

    func testCrossingLocalMidnightAllowsANewCheck() {
        let store = InMemoryAutoCheckStore()
        policy(store: store, now: lateNight).markChecked()
        XCTAssertTrue(policy(store: store, now: afterMidnight).shouldAutoCheck())
    }

    func testRewindingTheClockDoesNotLockChecksOutForever() {
        let store = InMemoryAutoCheckStore()
        policy(store: store, now: afterMidnight).markChecked()
        // Device clock moved back a day: the stored key is a *different* day, so a check is
        // allowed. Both Android and this implementation accept that trade-off (the alternative,
        // "ignore anything older than the stored day", needs a real timestamp instead of a key).
        XCTAssertTrue(policy(store: store, now: lateNight).shouldAutoCheck())
    }

    func testDayKeyIsPaddedAndStable() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let subject = AutoCheckPolicy(store: InMemoryAutoCheckStore(), calendar: calendar)
        // 2026-01-05 00:00:00 UTC — month/day must keep their leading zeros.
        XCTAssertEqual(subject.dayKey(for: Date(timeIntervalSince1970: 1_767_571_200)), "2026-01-05")
    }

    func testUpdateCheckerExposesTheSameRule() {
        let store = InMemoryAutoCheckStore()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let checker = UpdateChecker(
            configURL: URL(string: "https://example.com/update.json")!,
            skippedVersionStore: InMemorySkippedVersionStore(),
            autoCheckPolicy: AutoCheckPolicy(
                store: store,
                calendar: calendar,
                now: { self.lateNight }
            )
        )
        XCTAssertTrue(checker.shouldAutoCheck())
        checker.markAutoChecked()
        XCTAssertFalse(checker.shouldAutoCheck())
    }
}
