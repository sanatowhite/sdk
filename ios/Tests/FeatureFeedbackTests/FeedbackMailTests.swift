import XCTest
@testable import FeatureFeedback
import AppKitCommon

/// The composed mail — subject, body, and which attachments survive — plus the mailto: encoding.
final class FeedbackMailTests: XCTestCase {
    private let buildInfo = AppBuildInfo(
        bundleIdentifier: "com.example.app",
        appName: "Example",
        versionName: "1.4.0",
        buildNumber: "42",
        versionCode: 42,
        gitSHA: "abc1234",
        isDebugBuild: false
    )

    func testSubjectCarriesAppVersionAndSHA() {
        XCTAssertEqual(FeedbackMailBuilder.subject(buildInfo: buildInfo), "Feedback — Example 1.4.0 (abc1234)")
    }

    func testSubjectSaysUnknownRatherThanDroppingTheSHAWhenAbsent() {
        let noSha = AppBuildInfo(
            bundleIdentifier: "com.example.app",
            appName: "Example",
            versionName: "1.0",
            buildNumber: "1",
            versionCode: 1,
            isDebugBuild: true
        )
        XCTAssertTrue(FeedbackMailBuilder.subject(buildInfo: noSha).contains("(unknown)"))
    }

    func testBodyAppendsTheDeviceSnapshotAfterTheMessage() {
        let mail = FeedbackMailBuilder.mail(
            draft: FeedbackDraft(message: "  It crashed on launch  "),
            buildInfo: buildInfo,
            recipient: "support@example.com",
            device: "iPhone",
            os: "Version 27.0 (Build 24A1)"
        )
        XCTAssertTrue(mail.body.hasPrefix("It crashed on launch"), "the user's words come first and are trimmed")
        XCTAssertTrue(mail.body.contains("App: com.example.app 1.4.0 (42)"))
        XCTAssertTrue(mail.body.contains("Git SHA: abc1234"))
        XCTAssertTrue(mail.body.contains("Device: iPhone"))
        XCTAssertTrue(mail.body.contains("OS: Version 27.0 (Build 24A1)"))
    }

    func testAttachmentsAreDroppedWhenDiagnosticsAreOff() {
        let attachment = FeedbackAttachment(filename: "log.txt", mimeType: "text/plain", contents: Data("x".utf8))
        let optedOut = FeedbackMailBuilder.mail(
            draft: FeedbackDraft(message: "hello", includeDiagnostics: false),
            buildInfo: buildInfo,
            recipient: "support@example.com",
            attachments: [attachment]
        )
        XCTAssertTrue(optedOut.attachments.isEmpty, "the draft's opt-out must be honoured by the builder, not just the UI")

        let optedIn = FeedbackMailBuilder.mail(
            draft: FeedbackDraft(message: "hello", includeDiagnostics: true),
            buildInfo: buildInfo,
            recipient: "support@example.com",
            attachments: [attachment]
        )
        XCTAssertEqual(optedIn.attachments, [attachment])
    }

    func testBodyRespectsTheLengthClampTheCounterShowed() {
        let long = String(repeating: "a", count: FeedbackDraft.maxMessageLength + 100)
        let body = FeedbackMailBuilder.body(draft: FeedbackDraft(message: long), buildInfo: buildInfo)
        let messagePart = body.components(separatedBy: "\n\n").first ?? ""
        XCTAssertEqual(messagePart.count, FeedbackDraft.maxMessageLength)
    }

    func testMailtoURLCarriesSubjectAndBodyPercentEncoded() {
        let mail = FeedbackMail(
            recipient: "support@example.com",
            subject: "Feedback — Example 1.4.0 (abc1234)",
            body: "It crashed & burned\nline two"
        )
        let url = try! XCTUnwrap(MailtoMailComposer.url(for: mail))
        XCTAssertEqual(url.scheme, "mailto")

        let components = try! XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "support@example.com")
        let items = try! XCTUnwrap(components.queryItems)
        XCTAssertEqual(items.first { $0.name == "subject" }?.value, mail.subject)
        XCTAssertEqual(
            items.first { $0.name == "body" }?.value,
            mail.body,
            "a body containing & and a newline must survive the round trip"
        )
        XCTAssertFalse(url.absoluteString.contains(" \n"), "the URL must be encoded, not raw")
    }

    func testOutcomeMessagingOnlySurfacesTheDeadEnds() {
        XCTAssertNil(FeedbackComposeOutcome.presented.userMessage)
        XCTAssertNil(FeedbackComposeOutcome.openedExternally.userMessage)
        XCTAssertEqual(FeedbackComposeOutcome.unavailable("No mail app").userMessage, "No mail app")
        XCTAssertTrue(FeedbackComposeOutcome.presented.isSuccess)
        XCTAssertFalse(FeedbackComposeOutcome.unavailable("x").isSuccess)
    }
}
