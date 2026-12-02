import XCTest
@testable import FeatureSettings

/// The update-check row: what it says, when it is tappable, and the throttle rule that must not apply
/// to a user-initiated check.
final class UpdateCheckRowTests: XCTestCase {
    func testIdleRowIsTappableAndSaysNothingExtra() {
        let model = UpdateCheckRowModel(state: .idle)
        XCTAssertEqual(model.title, "Check for updates")
        XCTAssertNil(model.subtitle)
        XCTAssertFalse(model.isBusy)
        XCTAssertTrue(model.isEnabled)
    }

    func testCheckingRowCannotBeTappedAgain() {
        // Double-tapping must not fire two requests, and the label must not keep saying "Check".
        let model = UpdateCheckRowModel(state: .checking)
        XCTAssertTrue(model.isBusy)
        XCTAssertFalse(model.isEnabled)
        XCTAssertEqual(model.subtitle, "Checking…")
    }

    func testUpToDateAndFailureAreDistinguishable() {
        let upToDate = UpdateCheckRowModel(state: .upToDate)
        let failed = UpdateCheckRowModel(state: .failed("boom"))
        XCTAssertEqual(upToDate.subtitle, "You're up to date.")
        XCTAssertEqual(failed.subtitle, "Couldn't check for updates.")
        XCTAssertNotEqual(upToDate, failed, "a failed check must not render as success")
        XCTAssertTrue(failed.isFailure)
        XCTAssertFalse(upToDate.isFailure)
        XCTAssertTrue(failed.isEnabled, "the user must be able to retry")
    }

    func testAvailableVersionIsInterpolatedFromTheTemplate() {
        let model = UpdateCheckRowModel(state: .updateAvailable(versionName: "2.1.0"))
        XCTAssertEqual(model.subtitle, "Version 2.1.0 is available.")
        XCTAssertFalse(model.isBusy)
    }

    func testCustomTextsReplaceEveryDefault() {
        var texts = SettingsTexts.default
        texts.checkForUpdatesTitle = "Cerca aggiornamenti"
        texts.updateAvailableTemplate = "La versione {version} è disponibile."

        let model = UpdateCheckRowModel(state: .updateAvailable(versionName: "3.0"), texts: texts)
        XCTAssertEqual(model.title, "Cerca aggiornamenti")
        XCTAssertEqual(model.subtitle, "La versione 3.0 è disponibile.")
    }

    func testOnlyAutomaticChecksAreThrottled() {
        // The whole reason the row exists as a *manual* trigger: AutoCheckPolicy allows one automatic
        // check per calendar day, and gating a button on it makes the button a no-op until midnight.
        XCTAssertFalse(UpdateCheckTrigger.manual.isThrottled)
        XCTAssertFalse(UpdateCheckTrigger.manual.requiresPolicyPreflight)
        XCTAssertTrue(UpdateCheckTrigger.automatic.isThrottled)
        XCTAssertTrue(UpdateCheckTrigger.automatic.requiresPolicyPreflight)
    }

    func testUpdateRowDisappearsWhenTheHostHasNoChecker() {
        let withoutCheck = SettingsCatalog.rows(showsUpdateCheck: false)
        XCTAssertFalse(withoutCheck.contains { $0.kind == .checkForUpdates })

        let withCheck = SettingsCatalog.rows(showsUpdateCheck: true)
        XCTAssertTrue(withCheck.contains { $0.kind == .checkForUpdates })
        // The row is not a toggle, so it must never be grouped with the preferences.
        XCTAssertFalse(withCheck.first { $0.kind == .checkForUpdates }?.isToggle ?? true)
    }

    func testRowTitlesFollowTheInjectedTexts() {
        var texts = SettingsTexts.default
        texts.privacyPolicyTitle = "Datenschutz"
        texts.termsOfServiceTitle = "Nutzungsbedingungen"
        texts.checkForUpdatesTitle = "Nach Updates suchen"

        let rows = SettingsCatalog.rows(texts: texts)
        XCTAssertEqual(rows.first { $0.kind == .privacyPolicy }?.title, "Datenschutz")
        XCTAssertEqual(rows.first { $0.kind == .termsOfService }?.title, "Nutzungsbedingungen")
        XCTAssertEqual(rows.first { $0.kind == .checkForUpdates }?.title, "Nach Updates suchen")
    }
}
