import Foundation
import XCTest

@testable import AppKitUpdateChecker

/// Version comparison, edge by edge.
///
/// Two comparators must never be mixed up: the numeric build number (`CFBundleVersion` when it is an
/// integer, which is what the config endpoint sends as `versionCode`) wins whenever both sides have
/// one, and the dotted comparison of the marketing version is only the fallback. The dangerous
/// mistakes are (a) letting a marketing version override a build number and (b) comparing dotted
/// segments as strings — `"1.10" < "1.9"` would then make every `.10` release invisible.
///
/// Several cases below **pin sharp edges rather than endorse them** (marked `PIN:`). They are the
/// documented "predictable, not clever" contract of `compareDotted`; if someone ever makes that
/// function smarter, these tests are where the semantics change should be argued, not discovered.
final class VersionCompareEdgeCaseTests: XCTestCase {
    // MARK: - The numeric build number decides whenever both sides have one

    func testBuildNumberBeatsAContradictingVersionName() {
        // Remote name looks older, remote build number is newer -> newer.
        XCTAssertTrue(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 43, versionName: "0.1"),
            current: UpdateVersion(versionCode: 42, versionName: "9.9")
        ))
        // Remote name looks newer, remote build number is older -> not newer. A server rollback that
        // ships a "1.0.0" marketing version on build 41 must not prompt build-42 users.
        XCTAssertFalse(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 41, versionName: "9.9"),
            current: UpdateVersion(versionCode: 42, versionName: "0.1")
        ))
    }

    func testEqualBuildNumbersAreNotAnUpdateEvenWhenTheNamesDiffer() {
        // Same build, different marketing string: still the same binary.
        XCTAssertFalse(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 43, versionName: "1.5.0"),
            current: UpdateVersion(versionCode: 43, versionName: "1.4.0")
        ))
        XCTAssertFalse(VersionCompare.isNewer(remoteVersionCode: 43, currentVersionCode: 43))
    }

    func testDowngradeIsNotAnUpdate() {
        XCTAssertFalse(VersionCompare.isNewer(remoteVersionCode: 41, currentVersionCode: 42))
        XCTAssertFalse(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 0, versionName: "1.2.9"),
            current: UpdateVersion(versionCode: 0, versionName: "1.3")
        ))
    }

    func testFullComparisonAgreesWithTheNumericOneWhenBothAreUsable() {
        let pairs = [(43, 42), (42, 42), (41, 42), (1, 2), (100, 99)]
        for (remote, current) in pairs {
            XCTAssertEqual(
                VersionCompare.isNewer(
                    remote: UpdateVersion(versionCode: remote, versionName: "x"),
                    current: UpdateVersion(versionCode: current, versionName: "y")
                ),
                VersionCompare.isNewer(remoteVersionCode: remote, currentVersionCode: current),
                "mismatch for \(remote) vs \(current)"
            )
        }
    }

    // MARK: - Fallback to the dotted name

    func testFallbackTriggersWhenEitherSideHasNoUsableBuildNumber() {
        // Installed side has none (a dotted `CFBundleVersion` such as "1.2.3" -> 0).
        XCTAssertTrue(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 43, versionName: "1.10"),
            current: UpdateVersion(versionCode: 0, versionName: "1.9")
        ))
        // Remote side has none.
        XCTAssertFalse(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 0, versionName: "1.9"),
            current: UpdateVersion(versionCode: 43, versionName: "1.10")
        ))
        // Neither has one.
        XCTAssertTrue(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 0, versionName: "2.0"),
            current: UpdateVersion(versionCode: 0, versionName: "1.99.99")
        ))
    }

    func testMissingVersionFieldsFallBackToAnEmptyNameAndNeverReportAnUpdate() {
        // Both sides empty: nothing to compare, and "no information" must never become "update
        // available" (that would loop the prompt forever).
        XCTAssertFalse(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 0, versionName: ""),
            current: UpdateVersion(versionCode: 0, versionName: "")
        ))
        // A named remote against a blank installed build is newer — see the sharp edge below.
        XCTAssertTrue(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 0, versionName: "1.0"),
            current: UpdateVersion(versionCode: 0, versionName: "")
        ))
    }

    func testNegativeOrZeroBuildNumbersAreIgnoredRatherThanCompared() {
        // The single-field comparator refuses to compare "unknown" numbers at all...
        XCTAssertFalse(VersionCompare.isNewer(remoteVersionCode: -5, currentVersionCode: 42))
        XCTAssertFalse(VersionCompare.isNewer(remoteVersionCode: 43, currentVersionCode: -1))
        XCTAssertFalse(VersionCompare.isNewer(remoteVersionCode: 43, currentVersionCode: 0))
        // ...and the full comparator falls through to the names instead.
        XCTAssertFalse(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: -5, versionName: "1.0"),
            current: UpdateVersion(versionCode: 42, versionName: "9.9")
        ))
    }

    // MARK: - Dotted segments are numbers, not text

    func testDottedSegmentsCompareNumerically() {
        XCTAssertEqual(VersionCompare.compareDotted("1.10", "1.9"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.9", "1.10"), -1)
        XCTAssertEqual(VersionCompare.compareDotted("1.10.0", "1.9.9"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("2.0", "1.99.99"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("10.0.0", "9.99.99"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.0.10", "1.0.9"), 1)
    }

    func testTrailingZeroSegmentsAreEqualInBothDirections() {
        XCTAssertEqual(VersionCompare.compareDotted("1.2", "1.2.0"), 0)
        XCTAssertEqual(VersionCompare.compareDotted("1.2.0", "1.2"), 0)
        XCTAssertEqual(VersionCompare.compareDotted("1.2", "1.2.0.0"), 0)
        XCTAssertFalse(VersionCompare.isNewer(
            remote: UpdateVersion(versionCode: 0, versionName: "1.2.0"),
            current: UpdateVersion(versionCode: 0, versionName: "1.2")
        ))
    }

    func testLeadingZerosAreNumeric() {
        XCTAssertEqual(VersionCompare.compareDotted("1.02", "1.2"), 0)
        XCTAssertEqual(VersionCompare.compareDotted("01.0", "1.0"), 0)
    }

    // MARK: - PIN: non-numeric segments

    func testPrereleaseSuffixSortsNewerThanTheRelease() {
        // PIN: this is the sharp edge. Segments are compared as strings as soon as *either* side of a
        // segment is not an integer, and `"0-beta" > "0"` lexicographically. So "1.2.0-beta" is
        // treated as *newer* than "1.2.0" — the opposite of SemVer. It is accepted here because the
        // module deliberately avoids inventing a release-train model, and because Apple's
        // `CFBundleVersion` is supposed to be dotted integers; shipping a suffixed build number is
        // the mistake, and this function stays predictable about it rather than guessing.
        XCTAssertEqual(VersionCompare.compareDotted("1.2.0-beta", "1.2.0"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.2.0", "1.2.0-beta"), -1)
        XCTAssertEqual(VersionCompare.compareDotted("1.2.0-beta", "1.2.0-alpha"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.2.0-rc1", "1.2.0-rc2"), -1)
        XCTAssertEqual(VersionCompare.compareDotted("1.0-alpha", "1.0-alpha"), 0)
    }

    func testNonNumericSegmentAgainstANumericOneComparesAsText() {
        // PIN: "9" vs "10x" -> text comparison, so "9" wins. Same rule, same reason: a non-integer
        // segment is a publisher mistake, and the answer is deterministic rather than clever.
        XCTAssertEqual(VersionCompare.compareDotted("1.0.x", "1.0.5"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.0.10x", "1.0.9"), -1)
    }

    func testWhitespaceInsideASegmentMakesItNonNumeric() {
        // PIN: `Int("0 ")` is nil in Swift, so a stray space silently switches that segment (and only
        // that segment) to text comparison: "1.0 " sorts above "1.0".
        XCTAssertEqual(VersionCompare.compareDotted("1.0 ", "1.0"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1 .0", "1.0"), 1)
    }

    func testEmptyStringIsTheOldestPossibleVersion() {
        XCTAssertEqual(VersionCompare.compareDotted("", ""), 0)
        XCTAssertEqual(VersionCompare.compareDotted("", "0"), -1)
        XCTAssertEqual(VersionCompare.compareDotted("", "1.0"), -1)
        XCTAssertEqual(VersionCompare.compareDotted("1.0", ""), 1)
    }
}
