import XCTest
@testable import AppKitIntegrity

/// The signature comparison table. This is where "iOS is not Android" is enforced: team + bundle id
/// is the store-safe mode, certificates are the enterprise mode, and an unreadable identity is
/// `.unknown` — never `.match`.
final class SignatureVerifierTests: XCTestCase {
    private let team: SigningExpectation = .teamIdentifier("ABCDE12345", bundleIdentifier: "com.example.app")

    // MARK: - Team mode (the App Store case)

    func testTeamModeMatchesWhenTeamAndBundleAgree() {
        let state = SignatureVerifier.verify(.signed(), against: team)
        XCTAssertEqual(state, .match)
    }

    func testTeamModeMismatchesOnADifferentTeam() {
        let facts = SigningFacts.signed(teamIdentifier: "OTHER99999", applicationIdentifier: "OTHER99999.com.example.app")
        XCTAssertEqual(
            SignatureVerifier.verify(facts, against: team),
            .mismatch(actual: ["OTHER99999"], expected: ["ABCDE12345"])
        )
    }

    func testTeamModeMismatchesOnADifferentBundleIdentifierEvenWithTheRightTeam() {
        // The reason the bundle id is mandatory: another app from the same team is exactly the
        // substitution a team-only check would wave through.
        let facts = SigningFacts.signed(
            bundleIdentifier: "com.example.other",
            applicationIdentifier: "ABCDE12345.com.example.other"
        )
        XCTAssertEqual(
            SignatureVerifier.verify(facts, against: team),
            .mismatch(actual: ["com.example.other"], expected: ["com.example.app"])
        )
    }

    func testBundleIdentifierComparisonIgnoresCase() {
        let facts = SigningFacts.signed(bundleIdentifier: "COM.Example.App", applicationIdentifier: "ABCDE12345.COM.Example.App")
        XCTAssertEqual(SignatureVerifier.verify(facts, against: team), .match)
    }

    func testTeamComparisonIgnoresCase() {
        let expectation: SigningExpectation = .teamIdentifier("abcde12345", bundleIdentifier: "com.example.app")
        XCTAssertEqual(SignatureVerifier.verify(.signed(), against: expectation), .match)
    }

    func testUnreadableTeamIdentifierIsUnknownNotMatch() {
        // An ad-hoc / simulator build carries no team id. "Could not prove it" must not read as
        // "it matches" — that is the single most important line in this file.
        let facts = SigningFacts.signed(teamIdentifier: nil, applicationIdentifier: nil)
        guard case let .unknown(reason) = SignatureVerifier.verify(facts, against: team) else {
            return XCTFail("an unreadable team id must be .unknown")
        }
        XCTAssertTrue(reason.contains("team identifier"), reason)
    }

    func testApplicationIdentifierPrefixDisagreementIsAMismatch() {
        // The signature says our team; the entitlement claims another. Something rewrote the app.
        let facts = SigningFacts.signed(teamIdentifier: "ABCDE12345", applicationIdentifier: "HIJKL67890.com.example.app")
        XCTAssertEqual(
            SignatureVerifier.verify(facts, against: team),
            .mismatch(actual: ["HIJKL67890"], expected: ["ABCDE12345"])
        )
    }

    func testMissingApplicationIdentifierStillMatchesOnTheSignatureTeam() {
        let facts = SigningFacts.signed(applicationIdentifier: nil)
        XCTAssertEqual(SignatureVerifier.verify(facts, against: team), .match)
    }

    // MARK: - Certificate mode (enterprise / internal distribution)

    func testCertificateModeMatchesOnAnySharedDigest() {
        let facts = SigningFacts.signed(certificateDigests: ["aa11", "bb22"])
        let expectation: SigningExpectation = .certificateDigests(["bb22", "cc33"], bundleIdentifier: "com.example.app")
        XCTAssertEqual(SignatureVerifier.verify(facts, against: expectation), .match)
    }

    func testCertificateModeMismatchReportsBothSets() {
        let facts = SigningFacts.signed(certificateDigests: ["AA:11"])
        let expectation: SigningExpectation = .certificateDigests(["bb22"], bundleIdentifier: "com.example.app")
        XCTAssertEqual(
            SignatureVerifier.verify(facts, against: expectation),
            .mismatch(actual: ["aa11"], expected: ["bb22"])
        )
    }

    func testCertificateModeWithoutCertificatesIsUnknown() {
        // Ad-hoc signatures have no certificates at all. Unknown, not match, not mismatch.
        let facts = SigningFacts.signed(certificateDigests: [])
        let expectation: SigningExpectation = .certificateDigests(["bb22"], bundleIdentifier: "com.example.app")
        guard case let .unknown(reason) = SignatureVerifier.verify(facts, against: expectation) else {
            return XCTFail("no certificates must be .unknown")
        }
        XCTAssertTrue(reason.contains("certificate"), reason)
    }

    // MARK: - Unreadable inputs

    func testNoSigningFactsAtAllIsUnknown() {
        guard case let .unknown(reason) = SignatureVerifier.verify(nil, against: team) else {
            return XCTFail("nil facts must be .unknown")
        }
        XCTAssertTrue(reason.contains("code-signing"), reason)
    }

    func testUnreadableBundleIdentifierIsUnknown() {
        let facts = SigningFacts.signed(bundleIdentifier: nil)
        guard case let .unknown(reason) = SignatureVerifier.verify(facts, against: team) else {
            return XCTFail("unreadable bundle id must be .unknown")
        }
        XCTAssertTrue(reason.contains("bundle identifier"), reason)
    }

    // MARK: - Digest normalisation

    func testDigestsAreNormalisedOnBothSides() {
        let facts = SigningFacts.signed(certificateDigests: ["4A:1B:2C"])
        let expectation: SigningExpectation = .certificateDigests(["4a1b2c"], bundleIdentifier: "com.example.app")
        XCTAssertEqual(facts.certificateDigests, ["4a1b2c"])
        XCTAssertEqual(SignatureVerifier.verify(facts, against: expectation), .match)
    }
}
