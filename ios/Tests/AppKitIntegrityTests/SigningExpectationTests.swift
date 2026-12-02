import XCTest
@testable import AppKitIntegrity

/// "Forgot to configure it" must never become "always passes". Every incomplete expectation is
/// `.unknown`, and the reason names what is missing.
final class SigningExpectationTests: XCTestCase {
    func testCompleteTeamExpectationIsComplete() {
        XCTAssertNil(SigningExpectation.teamIdentifier("ABCDE12345", bundleIdentifier: "com.example.app").incompletenessReason)
    }

    func testCompleteCertificateExpectationIsComplete() {
        let expectation: SigningExpectation = .certificateDigests(["aa11"], bundleIdentifier: "com.example.app")
        XCTAssertNil(expectation.incompletenessReason)
    }

    func testEmptyBundleIdentifierIsIncomplete() {
        let expectation: SigningExpectation = .teamIdentifier("ABCDE12345", bundleIdentifier: "")
        XCTAssertNotNil(expectation.incompletenessReason)
    }

    func testWhitespaceOnlyBundleIdentifierIsIncomplete() {
        let expectation: SigningExpectation = .teamIdentifier("ABCDE12345", bundleIdentifier: "   ")
        XCTAssertNotNil(expectation.incompletenessReason)
    }

    func testEmptyTeamIdentifierIsIncomplete() {
        let expectation: SigningExpectation = .teamIdentifier("", bundleIdentifier: "com.example.app")
        XCTAssertNotNil(expectation.incompletenessReason)
    }

    func testEmptyDigestSetIsIncomplete() {
        let expectation: SigningExpectation = .certificateDigests([], bundleIdentifier: "com.example.app")
        XCTAssertNotNil(expectation.incompletenessReason)
    }

    func testAnIncompleteExpectationIsUnknownEvenWhenTheFactsMatchEverythingElse() {
        // The point of the rule: a half-configured host gets `.unknown`, not a comforting `.match`.
        let facts = SigningFacts.signed(bundleIdentifier: "com.example.app", teamIdentifier: "ABCDE12345")
        let expectation: SigningExpectation = .certificateDigests([], bundleIdentifier: "com.example.app")
        guard case let .unknown(reason) = SignatureVerifier.verify(facts, against: expectation) else {
            return XCTFail("an incomplete expectation must be .unknown")
        }
        XCTAssertTrue(reason.contains("certificate"), reason)
    }

    func testIncompleteBundleIdentifierWinsOverEverythingElse() {
        let expectation: SigningExpectation = .certificateDigests(["aa11"], bundleIdentifier: " ")
        guard case let .unknown(reason) = SignatureVerifier.verify(.signed(), against: expectation) else {
            return XCTFail("a missing bundle id must be .unknown")
        }
        XCTAssertTrue(reason.contains("bundle identifier"), reason)
    }

    func testCertificateDigestsAreNormalisedAtConstruction() {
        let expectation: SigningExpectation = .certificateDigests(["AA:BB:CC", "  DD "], bundleIdentifier: "com.example.app")
        guard case let .certificateDigests(digests) = expectation.requirement else {
            return XCTFail("wrong requirement")
        }
        XCTAssertEqual(digests, ["aabbcc", "dd"])
    }
}
