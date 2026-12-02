import XCTest
@testable import FeatureSettings

/// The consent gate: `nil` (store not read yet) must resolve to "required", never to "satisfied".
final class ConsentPolicyTests: XCTestCase {
    func testUnreadStoreRequiresConsent() {
        XCTAssertTrue(ConsentPolicy.isRequired(storedVersion: nil))
        XCTAssertFalse(ConsentPolicy.isSatisfied(storedVersion: nil))
    }

    func testOlderStoredVersionRequiresConsentAgain() {
        XCTAssertTrue(ConsentPolicy.isRequired(storedVersion: ConsentPolicy.currentVersion - 1))
        XCTAssertTrue(ConsentPolicy.isRequired(storedVersion: 0))
    }

    func testCurrentOrNewerStoredVersionSatisfiesTheGate() {
        XCTAssertFalse(ConsentPolicy.isRequired(storedVersion: ConsentPolicy.currentVersion))
        // A version from a future build (restored backup / downgrade) must not re-prompt forever.
        XCTAssertFalse(ConsentPolicy.isRequired(storedVersion: ConsentPolicy.currentVersion + 1))
    }

    func testDocumentAvailabilityDrivesWhetherALinkIsOffered() {
        var texts = SettingsTexts.default
        XCTAssertFalse(texts.hasDocument(for: .privacyPolicy), "a template ships no privacy policy")
        XCTAssertFalse(texts.hasDocument(for: .termsOfService))

        texts.privacyPolicyMarkdown = "# Privacy\nWe collect nothing."
        XCTAssertTrue(texts.hasDocument(for: .privacyPolicy))
        XCTAssertFalse(texts.hasDocument(for: .termsOfService))

        texts.termsOfServiceMarkdown = "   "
        XCTAssertFalse(texts.hasDocument(for: .termsOfService), "whitespace is not a document")
    }

    func testNonDocumentRowsReportAvailable() {
        let texts = SettingsTexts.default
        XCTAssertTrue(texts.hasDocument(for: .about))
        XCTAssertTrue(texts.hasDocument(for: .licenses))
        XCTAssertTrue(texts.hasDocument(for: .checkForUpdates))
    }
}
