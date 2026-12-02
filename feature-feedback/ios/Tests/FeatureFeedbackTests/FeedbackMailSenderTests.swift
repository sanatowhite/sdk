import AppKitCommon
import XCTest
@testable import FeatureFeedback

/// The send path with both collaborators stubbed: which attachments are read, and what happens when the
/// composer cannot send at all.
final class FeedbackMailSenderTests: XCTestCase {
    private let buildInfo = AppBuildInfo(
        bundleIdentifier: "com.example.app",
        appName: "Example",
        versionName: "1.0",
        buildNumber: "1",
        versionCode: 1,
        gitSHA: "abc",
        isDebugBuild: false
    )

    func testDiagnosticsOptInReadsAttachmentsAndPassesThemToTheComposer() async {
        let provider = StubAttachmentProvider(attachments: [
            FeedbackAttachment(filename: "logs.txt", mimeType: "text/plain", contents: Data("line".utf8)),
        ])
        let composer = StubComposer(outcome: .presented)
        let sender = FeedbackMailSender(composer: composer, attachmentProvider: provider, recipient: "support@example.com")

        let outcome = await sender.send(draft: FeedbackDraft(message: "broke", includeDiagnostics: true), buildInfo: buildInfo)

        XCTAssertEqual(outcome, .presented)
        XCTAssertEqual(provider.callCount, 1)
        XCTAssertEqual(composer.sent?.attachments.map(\.filename), ["logs.txt"])
        XCTAssertEqual(composer.sent?.recipient, "support@example.com")
    }

    func testDiagnosticsOptOutNeverTouchesTheLogStore() async {
        let provider = StubAttachmentProvider(attachments: [
            FeedbackAttachment(filename: "logs.txt", mimeType: "text/plain", contents: Data()),
        ])
        let composer = StubComposer(outcome: .openedExternally)
        let sender = FeedbackMailSender(composer: composer, attachmentProvider: provider, recipient: "support@example.com")

        let outcome = await sender.send(draft: FeedbackDraft(message: "broke", includeDiagnostics: false), buildInfo: buildInfo)

        XCTAssertEqual(outcome, .openedExternally)
        XCTAssertEqual(provider.callCount, 0, "reading/compressing archives nobody asked for is pure latency")
        XCTAssertTrue(composer.sent?.attachments.isEmpty ?? false)
    }

    func testAnUnavailableComposerIsReportedNotSwallowed() async {
        let composer = StubComposer(outcome: .unavailable("No mail account configured."))
        let sender = FeedbackMailSender(composer: composer, recipient: "support@example.com")

        let outcome = await sender.send(draft: FeedbackDraft(message: "broke"), buildInfo: buildInfo)

        XCTAssertEqual(outcome, .unavailable("No mail account configured."))
        XCTAssertFalse(sender.canCompose == false && outcome.isSuccess, "a composer that cannot send must not report success")
    }

    func testCanComposeIsForwardedFromTheComposer() {
        let sender = FeedbackMailSender(composer: StubComposer(canCompose: false), recipient: "x@y.z")
        XCTAssertFalse(sender.canCompose)

        let able = FeedbackMailSender(composer: StubComposer(canCompose: true), recipient: "x@y.z")
        XCTAssertTrue(able.canCompose)
    }

    func testDefaultAttachmentProviderSuppliesNothing() async {
        let attachments = await NoLogAttachmentProvider.shared.logAttachments()
        XCTAssertTrue(attachments.isEmpty, "a host without logging still gets a working feedback button")
    }
}

// MARK: - Stubs

// `@unchecked Sendable` because both protocols now require it (Swift 6). These are
// single-threaded stubs: the mutating methods run on the test's own task, and the assertions
// read `sent`/`callCount` after awaiting the call that wrote them.
private final class StubComposer: FeedbackMailComposer, @unchecked Sendable {
    let canCompose: Bool
    private let outcome: FeedbackComposeOutcome
    private(set) var sent: FeedbackMail?

    init(outcome: FeedbackComposeOutcome = .presented, canCompose: Bool = true) {
        self.outcome = outcome
        self.canCompose = canCompose
    }

    func compose(_ mail: FeedbackMail) async -> FeedbackComposeOutcome {
        sent = mail
        return outcome
    }
}

private final class StubAttachmentProvider: FeedbackLogAttachmentProvider, @unchecked Sendable {
    private let attachments: [FeedbackAttachment]
    private(set) var callCount = 0

    init(attachments: [FeedbackAttachment]) {
        self.attachments = attachments
    }

    func logAttachments() async -> [FeedbackAttachment] {
        callCount += 1
        return attachments
    }
}
