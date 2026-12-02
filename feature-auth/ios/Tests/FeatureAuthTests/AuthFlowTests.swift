import AppKitAuth
import XCTest
@testable import FeatureAuth

/// The navigation model. Android gets these properties from `NavHost` + `authGraph()` and can only
/// observe them through an instrumentation test; here the whole stack is a value, so "an illegal
/// transition is a no-op" is directly assertable.
final class AuthFlowTests: XCTestCase {
    func testStartsAtSignInAndPushesTheThreeChildScreens() {
        var flow = AuthFlow()
        XCTAssertEqual(flow.top, .signIn)

        XCTAssertTrue(flow.apply(.showSignUp))
        XCTAssertEqual(flow.stack, [.signIn, .signUp])

        flow.apply(.goBack)
        XCTAssertTrue(flow.apply(.showForgotPassword))
        XCTAssertEqual(flow.stack, [.signIn, .forgotPassword])

        flow.apply(.goBack)
        XCTAssertTrue(flow.apply(.showPhoneNumber))
        XCTAssertEqual(flow.stack, [.signIn, .phoneNumber])
    }

    func testCodeSentPushesTheCodeScreenWithOnlyTheMaskedNumber() {
        var flow = AuthFlow()
        flow.apply(.showPhoneNumber)
        XCTAssertTrue(flow.apply(.codeSent(verificationID: "vid-1", phoneNumberMasked: "+•••••••2671")))

        XCTAssertEqual(
            flow.top,
            .phoneCode(verificationID: "vid-1", phoneNumberMasked: "+•••••••2671")
        )
        // Going back must return to number entry so the user can correct a typo'd number.
        flow.apply(.goBack)
        XCTAssertEqual(flow.top, .phoneNumber)
    }

    func testCodeSentFromAnyOtherScreenIsIgnored() {
        var flow = AuthFlow(stack: [.signIn, .forgotPassword])
        XCTAssertFalse(flow.apply(.codeSent(verificationID: "x", phoneNumberMasked: "+•1")))
        XCTAssertEqual(flow.stack, [.signIn, .forgotPassword], "an illegal edge must not corrupt the stack")
    }

    func testForwardEdgesOnlyExistFromSignIn() {
        var flow = AuthFlow(stack: [.signIn, .signUp])
        XCTAssertFalse(flow.apply(.showSignUp), "no duplicate sign-up on the stack")
        XCTAssertFalse(flow.apply(.showPhoneNumber))
        XCTAssertEqual(flow.stack, [.signIn, .signUp])
    }

    func testSignedInEmptiesTheGraphSoTheHostTakesOver() {
        var flow = AuthFlow(stack: [.signIn, .signUp])
        XCTAssertTrue(flow.apply(.signedIn))
        XCTAssertTrue(flow.stack.isEmpty)
        XCTAssertFalse(flow.isPresentingAuthGraph)
        XCTAssertNil(flow.top)
    }

    func testSignedOutResetsToSignInFromAnywhere() {
        for stack: [AuthScene] in [
            [.signIn, .signUp],
            [.signIn, .phoneNumber, .phoneCode(verificationID: "v", phoneNumberMasked: "+•1")],
            [.account],
            [],
        ] {
            var flow = AuthFlow(stack: stack)
            XCTAssertTrue(flow.apply(.signedOut), "sign-out must be reachable from \(stack)")
            XCTAssertEqual(flow.stack, [.signIn])
        }
    }

    func testAccountPageLivesOutsideTheGraph() {
        var flow = AuthFlow(stack: [])
        XCTAssertTrue(flow.apply(.showAccount))
        XCTAssertEqual(flow.stack, [.account])

        flow.apply(.dismissAccount)
        XCTAssertTrue(flow.stack.isEmpty, "dismissing the account page returns to host content, not to sign-in")
    }

    func testAccountCannotBeOpenedFromInsideTheAuthGraph() {
        var flow = AuthFlow(stack: [.signIn])
        XCTAssertFalse(flow.apply(.showAccount))
        XCTAssertEqual(flow.stack, [.signIn])
    }

    func testDismissAccountFromAnyOtherSceneIsIgnored() {
        var flow = AuthFlow(stack: [.signIn, .signUp])
        XCTAssertFalse(flow.apply(.dismissAccount))
        XCTAssertEqual(flow.stack, [.signIn, .signUp])
    }

    func testBackAtTheRootIsANoOp() {
        var flow = AuthFlow()
        XCTAssertFalse(flow.apply(.goBack), "the host owns what happens outside the graph")
        XCTAssertEqual(flow.stack, [.signIn])
    }

    func testForwardEdgeTableMatchesTheActionsTheScreensEmit() {
        let signInEdges = AuthGraph.forwardEdges(from: .signIn).map { $0.1 }
        XCTAssertEqual(signInEdges, [.signUp, .forgotPassword, .phoneNumber])
        XCTAssertTrue(AuthGraph.forwardEdges(from: .signUp).isEmpty)
        XCTAssertTrue(AuthGraph.forwardEdges(from: nil).isEmpty)
    }

    func testPopToRootKeepsOnlyTheRoot() {
        var flow = AuthFlow(stack: [.signIn, .signUp])
        flow.popToRoot()
        XCTAssertEqual(flow.stack, [.signIn])
    }
}
