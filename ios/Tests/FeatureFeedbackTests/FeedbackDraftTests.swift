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
