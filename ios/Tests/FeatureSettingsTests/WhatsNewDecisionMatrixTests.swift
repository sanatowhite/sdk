import XCTest

@testable import FeatureSettings

/// The full "What's New" decision table, plus the changelog list boundaries.
///
/// The four situations a launch can be in are: fresh install, upgrade, upgrade with no entry for this
/// build, and "already seen" (which also covers a downgrade — a restored backup or a reinstall of an
/// older build leaves a stored version *ahead* of the running one). Getting one of them wrong is the
/// Android-side bug this type was written against: treating "not yet known" as "already seen"
/// suppresses the sheet forever.
final class WhatsNewDecisionMatrixTests: XCTestCase {
    private let entries = [
        ChangelogEntry(versionCode: 10, versionName: "1.10", date: "2026-10-01", highlights: ["Sync rewrite"]),
        ChangelogEntry(versionCode: 9, versionName: "1.9", date: "2026-09-01", highlights: ["Dark mode"]),
        ChangelogEntry(versionCode: 3, versionName: "1.3", date: "2026-03-01", highlights: ["Faster sync"]),
        ChangelogEntry(versionCode: 2, versionName: "1.2", date: "2026-02-01", highlights: ["Share sheet"]),
        ChangelogEntry(versionCode: 1, versionName: "1.0", date: "2026-01-01", highlights: ["First release"]),
    ]

    // MARK: - The four situations

    func testFreshInstallIsHidden() {
        // lastSeen == 0 means "nothing was ever seen". A brand-new install has no previous version, so
        // a sheet would describe changes the user never experienced.
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 0, currentVersionCode: 3, entries: entries),
            .hidden
        )
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 0, currentVersionCode: 10, entries: entries),
            .hidden
        )
    }

    func testUpgradeShowsExactlyTheEntryOfTheRunningBuild() {
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 2, currentVersionCode: 3, entries: entries),
            .show(entries[2])
        )
        // An upgrade that skipped several releases still shows only the newest one, not a merged list.
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 1, currentVersionCode: 10, entries: entries),
            .show(entries[0])
        )
    }

    func testUpgradeWithNoEntryForThisBuildIsHidden() {
        // Restored `.hidden` — not `.waiting` — because the host must still record "this build has been
        // seen", otherwise the check repeats on every launch forever.
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 3, currentVersionCode: 7, entries: entries),
            .hidden
        )
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 3, currentVersionCode: 7, entries: []),
            .hidden
        )
    }

    func testAlreadySeenThisBuildIsHidden() {
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 3, currentVersionCode: 3, entries: entries),
            .hidden
        )
    }

    func testDowngradeIsHidden() {
        // A stored version ahead of the running build (restored backup, reinstall of an older build):
        // there is nothing new to announce, and `1..<current` never contains a larger value.
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 10, currentVersionCode: 3, entries: entries),
            .hidden
        )
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 4, currentVersionCode: 3, entries: entries),
            .hidden
        )
    }

    func testAnUnknownStoredVersionWaitsAndIsNeverMistakenForHidden() {
        // The distinction that matters: the host is allowed to record "seen" after `.hidden`, but must
        // not after `.waiting` (the value simply has not arrived yet).
        let decision = ChangelogCatalog.decision(lastSeenVersionCode: nil, currentVersionCode: 3, entries: entries)

        XCTAssertEqual(decision, .waiting)
        XCTAssertNotEqual(decision, .hidden)
        if case .show = decision {
            XCTFail("an unknown stored version must not present a sheet")
        }
    }

    func testNegativeStoredVersionsNeverShow() {
        // `1..<current` is what the Android expression uses, so 0 and anything below it is excluded by
        // construction. Pinned because "(-1) < current" is the intuitive-but-wrong way to read it.
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: -1, currentVersionCode: 3))
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: -1, currentVersionCode: 3, entries: entries),
            .hidden
        )
    }

    // MARK: - shouldShowWhatsNew boundary table

    /// **Regression test for a real crash.** `(1..<currentVersionCode)` traps when
    /// `currentVersionCode <= 0` — Swift's `1..<0` is a fatal error, unlike Kotlin's `1 until 0` which
    /// is simply empty. `currentVersionCode` comes from the host's `CFBundleVersion`, and a dotted one
    /// (`"1.2.3"`) reads as `0` through `Int(_:) ?? 0`, so this crashed the "What's New" check at
    /// launch. Reaching the assertions below at all is the test.
    func testAnUnknownRunningBuildDoesNotTrap() {
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 1, currentVersionCode: 0))
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 0, currentVersionCode: 0))
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 1, currentVersionCode: -1))
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 1, currentVersionCode: Int.min))
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 3, currentVersionCode: 0, entries: entries),
            .hidden
        )
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: nil, currentVersionCode: 0, entries: entries),
            .waiting,
            "an unknown stored version still waits, whatever the running build says"
        )
    }

    func testShouldShowWhatsNewBoundaries() {
        let cases: [(lastSeen: Int, current: Int, expected: Bool)] = [
            (0, 0, false),   // bogus build with nothing seen
            (0, 1, false),   // first launch of the first release: nothing to compare
            (1, 1, false),   // same build
            (1, 2, true),    // the one upgrade case
            (2, 1, false),   // downgrade
            (5, 5, false),
            (1, 0, false),   // running build unknown: `1..<0` is empty
            (Int.max, 1, false),
        ]

        for item in cases {
            XCTAssertEqual(
                ChangelogCatalog.shouldShowWhatsNew(
                    lastSeenVersionCode: item.lastSeen,
                    currentVersionCode: item.current
                ),
                item.expected,
                "lastSeen \(item.lastSeen) vs current \(item.current)"
            )
        }
    }

    // MARK: - entries(newerThan:) boundaries

    func testEntriesNewerThanExcludesTheBoundaryItself() {
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: 3, in: entries).map(\.versionCode), [10, 9])
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: 9, in: entries).map(\.versionCode), [10])
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: 10, in: entries), [])
    }

    func testEntriesNewerThanComparesNumbersNotStrings() {
        // "10" < "9" as text, so a string sort would put 1.9 above 1.10 in the About page list.
        let two = [
            ChangelogEntry(versionCode: 9, versionName: "1.9", date: "2026-09-01", highlights: []),
            ChangelogEntry(versionCode: 10, versionName: "1.10", date: "2026-10-01", highlights: []),
        ]

        XCTAssertEqual(ChangelogCatalog.entries(newerThan: 0, in: two).map(\.versionName), ["1.10", "1.9"])
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: 9, in: two).map(\.versionName), ["1.10"])
    }

    func testEntriesNewerThanSortsUnsortedInputNewestFirst() {
        let shuffled = [entries[1], entries[4], entries[2], entries[0], entries[3]]

        XCTAssertEqual(
            ChangelogCatalog.entries(newerThan: -1, in: shuffled).map(\.versionCode),
            [10, 9, 3, 2, 1]
        )
    }

    func testTheAboutPageConventionReturnsEverything() {
        // `SettingsScreen` asks for `newerThan: -1` to render the full history; that call must keep
        // returning every entry even for a version code of 0.
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: -1, in: entries).count, entries.count)
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: 0, in: entries).count, entries.count)
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: -1, in: []), [])
    }

    func testLatestEntryMatchesTheExactBuildOnly() {
        XCTAssertEqual(ChangelogCatalog.latestEntry(forVersionCode: 9, in: entries)?.versionName, "1.9")
        // A marketing version must not be matched against `versionCode`, and a missing build is nil
        // rather than the newest entry.
        XCTAssertNil(ChangelogCatalog.latestEntry(forVersionCode: 42, in: entries))
        XCTAssertNil(ChangelogCatalog.latestEntry(forVersionCode: 0, in: entries))
    }

    func testTheSheetOnlyEverShowsTheRunningBuildsEntryNotTheNewest() {
        // The case a naive `entries.first` would get wrong if the server pre-published the next
        // release: the sheet must describe the build the user is running.
        let withUpcoming = entries + [
            ChangelogEntry(versionCode: 11, versionName: "1.11 (unreleased)", date: "2026-11-01", highlights: ["…"]),
        ]

        guard case let .show(entry) = ChangelogCatalog.decision(
            lastSeenVersionCode: 9, currentVersionCode: 10, entries: withUpcoming
        ) else {
            return XCTFail("expected the entry for build 10")
        }
        XCTAssertEqual(entry.versionCode, 10)
    }
}
