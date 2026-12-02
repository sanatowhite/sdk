import XCTest
@testable import FeatureLicenses

final class LicenseCatalogTests: XCTestCase {
    func testGroupsByLicenseAndSortsEverything() {
        let entries = [
            LicenseEntry(name: "Zeta", licenseName: "MIT"),
            LicenseEntry(name: "alpha", licenseName: "Apache-2.0"),
            LicenseEntry(name: "Beta", licenseName: "MIT"),
        ]
        let grouped = LicenseCatalog.grouped(entries)
        XCTAssertEqual(grouped.map(\.license), ["Apache-2.0", "MIT"])
        XCTAssertEqual(grouped[1].entries.map(\.name), ["Beta", "Zeta"], "case-insensitive name sort")
    }

    func testDuplicateEntriesAreDropped() {
        let entry = LicenseEntry(name: "Retrofit", version: "3.0", licenseName: "Apache-2.0")
        let grouped = LicenseCatalog.grouped([entry, entry, entry])
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped[0].entries.count, 1)
    }

    func testSameLibraryAtDifferentVersionsIsKeptSeparately() {
        let entries = [
            LicenseEntry(name: "Lib", version: "1.0", licenseName: "MIT"),
            LicenseEntry(name: "Lib", version: "2.0", licenseName: "MIT"),
        ]
        XCTAssertEqual(LicenseCatalog.grouped(entries)[0].entries.count, 2)
    }

    func testEmptyInputProducesNoSections() {
        XCTAssertTrue(LicenseCatalog.grouped([]).isEmpty)
    }
}
