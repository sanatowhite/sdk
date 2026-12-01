import AppKitAuth
import XCTest
@testable import FeatureAuth

/// Cold-start gate + sign-out detection. Both replace Android ViewModel logic that can only be
/// observed through an instrumentation test there.
final class AuthEntryPolicyTests: XCTestCase {
    private let user = AuthUser(uid: "u1", email: "a@b.com")

    func testUnknownIsResolvingNotSignedOut() {
        // The whole reason `AuthState` has a third case: collapsing unknown into signedOut flashes a
        // sign-in form for one frame on every cold start.
        XCTAssertEqual(AuthEntryPolicy.gate(for: .unknown), .resolving)
        XCTAssertFalse(AuthState.unknown.isSignedOut)
        XCTAssertFalse(AuthEntryPolicy.gate(for: .unknown).requiresAuthGraph)
        XCTAssertFalse(AuthEntryPolicy.gate(for: .unknown).mayShowContent)
    }

    func testSignedOutRequiresTheFlowAndSignedInDoesNot() {
        XCTAssertEqual(AuthEntryPolicy.gate(for: .signedOut(reason: .neverSignedIn)), .requiresSignIn)
        XCTAssertEqual(AuthEntryPolicy.gate(for: .signedIn(user)), .signedIn)
        XCTAssertTrue(AuthEntryPolicy.gate(for: .signedIn(user)).mayShowContent)
    }

    func testSplashTimeoutResolvesUnknownToSignInOnPurpose() {
        // Asymmetric by design: guessing "sign in" costs one frame, guessing "signed in" strands the
        // user on a screen that needs a session it does not have.
        XCTAssertEqual(AuthEntryPolicy.gateAfterSplashTimeout(for: .unknown), .requiresSignIn)
        XCTAssertEqual(
            AuthEntryPolicy.gateAfterSplashTimeout(for: .signedIn(user)),
            .signedIn,
            "a resolved session must not be downgraded by the timeout"
        )
        XCTAssertEqual(AuthEntryPolicy.splashTimeout, 1.5)
    }

    func testInitialFlowStartsAtSignInOnlyWhenSignInIsRequired() {
        XCTAssertEqual(AuthEntryPolicy.initialFlow(for: .resolving).stack, [.signIn])
        XCTAssertEqual(AuthEntryPolicy.initialFlow(for: .requiresSignIn).stack, [.signIn])
        XCTAssertTrue(AuthEntryPolicy.initialFlow(for: .signedIn).stack.isEmpty)
    }

    func testOnlySignedInToSignedOutCountsAsASignOut() {
        XCTAssertEqual(
            AuthSessionTransition.reason(from: .signedIn(user), to: .signedOut(reason: .userInitiated)),
            .userInitiated
        )
        XCTAssertEqual(
            AuthSessionTransition.reason(from: .signedIn(user), to: .signedOut(reason: .sessionExpired)),
            .sessionExpired
        )
        XCTAssertNil(
            AuthSessionTransition.reason(from: .unknown, to: .signedOut(reason: .neverSignedIn)),
            "a fresh install is not a sign-out; reacting to it double-navigates and double-reports"
        )
        XCTAssertNil(AuthSessionTransition.reason(from: .signedOut(reason: .userInitiated), to: .signedOut(reason: .sessionExpired)))
        XCTAssertNil(AuthSessionTransition.reason(from: .signedIn(user), to: .signedIn(user)))
    }

    func testAccountSummaryPrefersDisplayNameThenEmailThenPhone() {
        let full = AccountSummary(user: AuthUser(uid: "u", email: "a@b.com", displayName: "Ada", phoneNumber: "+1"))
        XCTAssertEqual(full.identity, "Ada")

        let noName = AccountSummary(user: AuthUser(uid: "u", email: "a@b.com", phoneNumber: "+1"))
        XCTAssertEqual(noName.identity, "a@b.com")

        let phoneOnly = AccountSummary(user: AuthUser(uid: "u", phoneNumber: "+1"))
        XCTAssertEqual(phoneOnly.identity, "+1")

        let emptyName = AccountSummary(user: AuthUser(uid: "u", email: "a@b.com", displayName: "   "))
        XCTAssertEqual(emptyName.identity, "a@b.com", "a blank display name must not produce a blank header")
    }

    func testVerificationNoteOnlyWhenAnAddressExistsAndIsUnverified() {
        let unverified = AccountSummary(user: AuthUser(uid: "u", email: "a@b.com", isEmailVerified: false))
        XCTAssertNotNil(unverified.verificationNote)

        let verified = AccountSummary(user: AuthUser(uid: "u", email: "a@b.com", isEmailVerified: true))
        XCTAssertNil(verified.verificationNote)

        let phoneOnly = AccountSummary(user: AuthUser(uid: "u", phoneNumber: "+1"))
        XCTAssertNil(phoneOnly.verificationNote, "nothing to verify, nothing to nag about")
    }

    func testAccountSummaryListsLinkedProvidersInCanonicalOrder() {
        let summary = AccountSummary(user: AuthUser(uid: "u", providers: [.apple, .password]))
        XCTAssertEqual(summary.providers, [.password, .apple])
    }
}
