import XCTest
@testable import FeatureUpdate
import AppKitUpdateChecker

final class UpdatePromptTextTests: XCTestCase {
    private func info(force: Bool, notes: String = "") -> UpdateInfo {
        UpdateInfo(
            versionCode: 43,
            versionName: "1.4.0",
            appStoreID: "1234567890",
            releaseNotes: notes,
            force: force
        )
    }

    func testOptionalUpdateOffersLater() {
        let text = UpdatePromptText.make(for: info(force: false, notes: "Fixes a crash"))
        XCTAssertEqual(text.title, "Update available")
        XCTAssertEqual(text.secondaryAction, "Later")
        XCTAssertTrue(text.body.contains("1.4.0"))
        XCTAssertTrue(text.body.contains("Fixes a crash"))
    }

    func testForcedUpdateHasNoEscapeHatch() {
        let text = UpdatePromptText.make(for: info(force: true))
        XCTAssertEqual(text.title, "Update required")
        XCTAssertNil(text.secondaryAction, "a forced update must not render a dismiss button")
    }

    func testEmptyReleaseNotesStillProduceReadableCopy() {
        let text = UpdatePromptText.make(for: info(force: false, notes: "   "))
        XCTAssertEqual(text.body, "Version 1.4.0 is available.")
    }

    func testStoreURLIsBuiltFromTheAppStoreID() {
        let url = UpdateLauncher.storeURL(for: info(force: false))
        XCTAssertEqual(url?.absoluteString, "https://apps.apple.com/app/id1234567890")
    }
}
