import XCTest
@testable import FeatureLicenses

/// The data-source seam: doing nothing must be valid, and a source's order must not leak into the page.
final class LicenseDataSourceTests: XCTestCase {
    func testNothingSuppliedMeansNoAttributions() async {
        let none = await LicenseCatalog.load()
        XCTAssertTrue(none.isEmpty)
        let empty = await EmptyLicenseDataSource.shared.licenseEntries()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(LicenseCatalog.count(none), 0)
    }

    func testStaticSourceServesTheSameListBothWays() async {
        let entries = [
            LicenseEntry(name: "AppKit", licenseName: "MIT"),
            LicenseEntry(name: "Retrofit", version: "3.0", licenseName: "Apache-2.0"),
        ]
        let source = StaticLicenseDataSource(entries: entries)
        XCTAssertEqual(source.allEntries(), entries, "a host that already holds the list should not have to await it")
        let loaded = await LicenseCatalog.load(from: source)
        XCTAssertEqual(loaded, entries)
    }

    func testLoadPreservesSourceOrderAndGroupingDecidesPresentation() async {
        // A generated manifest has no useful order; the page must derive its own. This is the property
        // that stops a "17 licenses" page from shuffling between launches.
        let shuffled = StaticLicenseDataSource(entries: [
            LicenseEntry(name: "zeta", licenseName: "MIT"),
            LicenseEntry(name: "Alpha", licenseName: "BSD-3"),
            LicenseEntry(name: "beta", licenseName: "MIT"),
        ])
        let loaded = await LicenseCatalog.load(from: shuffled)
        let grouped = LicenseCatalog.grouped(loaded)

        XCTAssertEqual(grouped.map(\.license), ["BSD-3", "MIT"])
        XCTAssertEqual(grouped[1].entries.map(\.name), ["beta", "zeta"])
        XCTAssertEqual(LicenseCatalog.count(loaded), 3)
    }

    func testCountMatchesRenderedRowsAfterDeduplication() async {
        let duplicated = StaticLicenseDataSource(entries: [
            LicenseEntry(name: "Lib", version: "1.0", licenseName: "MIT"),
            LicenseEntry(name: "Lib", version: "1.0", licenseName: "MIT"),
        ])
        let loaded = await LicenseCatalog.load(from: duplicated)
        XCTAssertEqual(LicenseCatalog.count(loaded), 1, "a duplicated attribution must not double-count in the subtitle")
    }
}
