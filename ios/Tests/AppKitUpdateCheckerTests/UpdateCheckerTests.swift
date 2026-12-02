import XCTest
@testable import AppKitUpdateChecker

private final class StubFetcher: ConfigFetcher {
    var data: Data
    var error: (any Error)?
    private(set) var fetchCount = 0

    init(data: Data = Data(), error: (any Error)? = nil) {
        self.data = data
        self.error = error
    }

    func fetch(_ url: URL) async throws -> Data {
        fetchCount += 1
        if let error { throw error }
        return data
    }
}

private final class StubVersionReader: CurrentVersionReader {
    var versionCode: Int
    var versionName: String

    init(versionCode: Int, versionName: String) {
        self.versionCode = versionCode
        self.versionName = versionName
    }
}

final class VersionCompareTests: XCTestCase {
    func testNumericBuildNumberWins() {
        XCTAssertTrue(VersionCompare.isNewer(remoteVersionCode: 43, currentVersionCode: 42))
        XCTAssertFalse(VersionCompare.isNewer(remoteVersionCode: 42, currentVersionCode: 42))
        // A missing/zero code means "unknown", never "older".
        XCTAssertFalse(VersionCompare.isNewer(remoteVersionCode: 43, currentVersionCode: 0))
    }

    func testDottedComparisonIsNumericNotLexicographic() {
        // The classic bug this exists to prevent: "1.10" must be newer than "1.9".
        XCTAssertEqual(VersionCompare.compareDotted("1.10", "1.9"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.9", "1.10"), -1)
        XCTAssertEqual(VersionCompare.compareDotted("2.0", "1.99.99"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.0", "1.0.0"), 0)
        XCTAssertEqual(VersionCompare.compareDotted("1.0.1", "1.0"), 1)
    }

    func testNonNumericSegmentsFallBackToStringCompare() {
        XCTAssertEqual(VersionCompare.compareDotted("1.0-beta", "1.0-alpha"), 1)
        XCTAssertEqual(VersionCompare.compareDotted("1.0-alpha", "1.0-alpha"), 0)
    }

    func testFullComparisonPrefersNumericWhenBothUsable() {
        let remote = UpdateVersion(versionCode: 10, versionName: "1.0")
        let current = UpdateVersion(versionCode: 9, versionName: "9.9")
        XCTAssertTrue(VersionCompare.isNewer(remote: remote, current: current))
    }

    func testFullComparisonFallsBackToVersionName() {
        let remote = UpdateVersion(versionCode: 0, versionName: "1.10")
        let current = UpdateVersion(versionCode: 0, versionName: "1.9")
        XCTAssertTrue(VersionCompare.isNewer(remote: remote, current: current))
    }
}

final class UpdateCheckerTests: XCTestCase {
    private let configURL = URL(string: "https://example.com/update.json")!

    private func json(
        versionCode: Int = 43,
        versionName: String = "1.4.0",
        appStoreID: String = "1234567890",
        force: Bool = false
    ) -> Data {
        Data(
            """
            {"versionCode":\(versionCode),"versionName":"\(versionName)","app_store_id":"\(appStoreID)",
             "release_notes":"Fixes","force":\(force)}
            """.utf8
        )
    }

    func testOffersNewerRelease() async {
        let checker = UpdateChecker(
            configURL: configURL,
            fetcher: StubFetcher(data: json()),
            currentVersionReader: StubVersionReader(versionCode: 42, versionName: "1.3.0"),
            skippedVersionStore: InMemorySkippedVersionStore()
        )
        let result = await checker.check()
        guard case let .available(info) = result else {
            return XCTFail("expected an available update, got \(result)")
        }
        XCTAssertEqual(info.versionCode, 43)
        XCTAssertEqual(info.storeURL?.absoluteString, "https://apps.apple.com/app/id1234567890")
    }

    func testUpToDateWhenRemoteIsNotNewer() async {
        let checker = UpdateChecker(
            configURL: configURL,
            fetcher: StubFetcher(data: json(versionCode: 42)),
            currentVersionReader: StubVersionReader(versionCode: 42, versionName: "1.4.0")
        )
        guard case .upToDate = await checker.check() else {
            return XCTFail("expected upToDate")
        }
    }

    /// Mirrors Android's `UpdateUrlPolicy`: a plain-http config document can be rewritten in
    /// transit, and the rewritten copy carries its own version/build, so it is refused rather than
    /// fetched. Also proves the rejection never asks the network at all.
    func testRefusesAnInsecureConfigURLWithoutFetching() async {
        let fetcher = StubFetcher(data: json())
        let checker = UpdateChecker(
            configURL: URL(string: "http://example.com/update.json")!,
            fetcher: fetcher,
            currentVersionReader: StubVersionReader(versionCode: 42, versionName: "1.3.0")
        )

        guard case let .error(message) = await checker.check() else {
            return XCTFail("an http config url must be refused")
        }
        XCTAssertTrue(message.contains("https"), "the reason should name the requirement: \(message)")
        XCTAssertEqual(fetcher.fetchCount, 0, "a rejected url must not be fetched")
    }

    func testRefusesANonHTTPConfigURLWithoutFetching() async {
        let checker = UpdateChecker(
            configURL: URL(string: "file:///tmp/update.json")!,
            fetcher: StubFetcher(data: json()),
            currentVersionReader: StubVersionReader(versionCode: 42, versionName: "1.3.0")
        )

        guard case let .error(message) = await checker.check() else {
            return XCTFail("a file:// config url must be refused")
        }
        XCTAssertTrue(message.contains("https"), message)
    }

    func testSkippedVersionSuppressesThatBuildButNotANewerOne() async {
        let store = InMemorySkippedVersionStore()
        let checker = UpdateChecker(
            configURL: configURL,
            fetcher: StubFetcher(data: json(versionCode: 43)),
            currentVersionReader: StubVersionReader(versionCode: 42, versionName: "1.3.0"),
            skippedVersionStore: store
        )
        checker.skipVersion(43)
        guard case .upToDate = await checker.check() else {
            return XCTFail("skipped build must not be offered again")
        }

        let newerChecker = UpdateChecker(
            configURL: configURL,
            fetcher: StubFetcher(data: json(versionCode: 44)),
            currentVersionReader: StubVersionReader(versionCode: 42, versionName: "1.3.0"),
            skippedVersionStore: store
        )
        guard case .available = await newerChecker.check() else {
            return XCTFail("a strictly newer build must prompt again")
        }
    }

    func testFetchFailureBecomesErrorResultNeverAThrow() async {
        let checker = UpdateChecker(
            configURL: configURL,
            fetcher: StubFetcher(error: UpdateCheckerError.fetchFailed("offline")),
            currentVersionReader: StubVersionReader(versionCode: 1, versionName: "1.0")
        )
        guard case .error = await checker.check() else {
            return XCTFail("a failed check must be reported as .error")
        }
    }

    func testMalformedConfigIsAnError() async {
        let checker = UpdateChecker(
            configURL: configURL,
            fetcher: StubFetcher(data: Data("{}".utf8)),
            currentVersionReader: StubVersionReader(versionCode: 1, versionName: "1.0")
        )
        guard case .error = await checker.check() else {
            return XCTFail("a malformed payload must be reported as .error")
        }
    }
}
