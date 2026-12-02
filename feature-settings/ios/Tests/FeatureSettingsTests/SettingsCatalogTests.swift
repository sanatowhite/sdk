import XCTest
@testable import FeatureSettings

final class SettingsCatalogTests: XCTestCase {
    func testEveryRowHasAUniqueID() {
        let ids = SettingsCatalog.rows.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testCrossFeatureRowsAreOptional() {
        let withoutOptional = SettingsCatalog.rows(showsLicenses: false, showsFeedback: false)
        XCTAssertFalse(withoutOptional.contains { $0.kind == .licenses })
        XCTAssertFalse(withoutOptional.contains { $0.kind == .feedback })
        // The other rows must survive — a consumer taking this module alone still gets settings.
        XCTAssertTrue(withoutOptional.contains { $0.kind == .privacyPolicy })
        XCTAssertTrue(withoutOptional.contains { $0.kind == .theme })
    }

    func testTogglesAreOnlyTheBooleanPreferences() {
        let toggles = SettingsCatalog.rows.filter(\.isToggle).map(\.kind)
        XCTAssertEqual(toggles, [.dynamicColor, .notifications, .telemetry])
    }

    func testCanonicalOrderPutsPreferencesBeforeLegal() {
        let kinds = SettingsCatalog.rows.map(\.kind)
        let notificationsIndex = try! XCTUnwrap(kinds.firstIndex(of: .notifications))
        let privacyIndex = try! XCTUnwrap(kinds.firstIndex(of: .privacyPolicy))
        XCTAssertLessThan(notificationsIndex, privacyIndex)
    }
}
