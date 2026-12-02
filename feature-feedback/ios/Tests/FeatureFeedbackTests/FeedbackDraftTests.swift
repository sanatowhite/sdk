import XCTest
@testable import FeatureFeedback

final class FeedbackDraftTests: XCTestCase {
    func testEmptyDraftIsNotSubmittable() {
        XCTAssertFalse(FeedbackDraft().isSubmittable)
        XCTAssertFalse(FeedbackDraft(message: "   \n  ").isSubmittable)
    }

    func testTooShortMessageIsRejected() {
        XCTAssertFalse(FeedbackDraft(message: "hi").isSubmittable)
        XCTAssertTrue(FeedbackDraft(message: "help").isSubmittable)
    }

    func testWhitespaceIsTrimmedBeforeValidating() {
        let draft = FeedbackDraft(message: "   something broke   ")
        XCTAssertEqual(draft.trimmedMessage, "something broke")
        XCTAssertTrue(draft.isSubmittable)
    }

    func testOverlongMessageIsClampedInThePayload() {
        let draft = FeedbackDraft(message: String(repeating: "a", count: FeedbackDraft.maxMessageLength + 50))
        XCTAssertFalse(draft.isSubmittable, "the button must reflect the real limit")
        XCTAssertEqual(draft.payload.count, FeedbackDraft.maxMessageLength)
    }
}

/// Attaching diagnostics sends whatever the app has been doing, including third-party content the
/// user was looking at. It is a choice, so the default must be "not attached" — the Android module's
/// two attachment toggles were changed from `true` to `false` for the same reason.
final class FeedbackDraftAttachmentDefaultTests: XCTestCase {
    func testDiagnosticsAreNotAttachedByDefault() {
        XCTAssertFalse(FeedbackDraft().includeDiagnostics)
        XCTAssertFalse(FeedbackDraft(message: "something broke").includeDiagnostics)
    }

    func testOptingInIsStillPossible() {
        XCTAssertTrue(FeedbackDraft(message: "something broke", includeDiagnostics: true).includeDiagnostics)
    }
}
