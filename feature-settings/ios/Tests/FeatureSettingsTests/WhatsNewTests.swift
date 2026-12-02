import XCTest
@testable import FeatureSettings

/// "What's New" gating. The bug this table exists to prevent is on the Android side's record: an
/// unknown stored version being treated as "already seen" suppresses the sheet forever.
final class WhatsNewTests: XCTestCase {
    private let entries = [
        ChangelogEntry(versionCode: 3, versionName: "1.3", date: "2026-03-01", highlights: ["Faster sync"]),
        ChangelogEntry(versionCode: 2, versionName: "1.2", date: "2026-02-01", highlights: ["Dark mode"]),
        ChangelogEntry(versionCode: 1, versionName: "1.0", date: "2026-01-01", highlights: ["First release"]),
    ]

    func testFreshInstallNeverShowsEvenAtALaterBuild() {
        // lastSeen == 0 means "never seen anything": a brand-new install has no previous version to
        // be updated from, so the sheet would be describing changes the user never experienced.
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 0, currentVersionCode: 1))
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 0, currentVersionCode: 9))
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 0, currentVersionCode: 3, entries: entries),
            .hidden
        )
    }

    func testUpgradeFromAnOlderSeenBuildShows() {
        XCTAssertTrue(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 2, currentVersionCode: 3))
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 2, currentVersionCode: 3, entries: entries),
            .show(entries[0])
        )
    }

    func testAlreadySeenThisBuildStaysHidden() {
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 3, currentVersionCode: 3))
        // A stored value *ahead* of the running build (downgrade, restored backup) must also not show.
        XCTAssertFalse(ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode: 4, currentVersionCode: 3))
    }

    func testUnknownStoredVersionWaitsInsteadOfAssumingSeen() {
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: nil, currentVersionCode: 3, entries: entries),
            .waiting
        )
    }

    func testUpgradeWithoutAnEntryForThisBuildIsHiddenNotAEmptySheet() {
        XCTAssertEqual(
            ChangelogCatalog.decision(lastSeenVersionCode: 1, currentVersionCode: 7, entries: entries),
            .hidden
        )
    }

    func testOnlyTheEntryForThisBuildIsPresented() {
        XCTAssertEqual(ChangelogCatalog.latestEntry(forVersionCode: 2, in: entries)?.versionName, "1.2")
        XCTAssertNil(ChangelogCatalog.latestEntry(forVersionCode: 42, in: entries))
    }

    func testChangelogForTheAboutPageIsNewerFirst() {
        XCTAssertEqual(ChangelogCatalog.entries(newerThan: 1, in: entries).map(\.versionCode), [3, 2])
        XCTAssertTrue(ChangelogCatalog.entries(newerThan: 3, in: entries).isEmpty)
    }
}
