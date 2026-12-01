import AppKitUpdateChecker
import XCTest

@testable import FeatureUpdate

/// The App Store hand-off and the prompt copy.
///
/// On iOS the "install" step is entirely the OS's: the SDK can only open the Store page, so the URL
/// shape and the "what happens when there is no usable id" answer are the whole feature. And the copy
/// rules are real behaviour, not cosmetics — a `force: true` release that renders a "Later" button is
/// a rollout that never happens.
final class UpdateLauncherTests: XCTestCase {
    private func info(
        versionCode: Int = 43,
        versionName: String = "1.4.0",
        appStoreID: String = "1234567890",
        notes: String = "",
        force: Bool = false
    ) -> UpdateInfo {
        UpdateInfo(
            versionCode: versionCode,
            versionName: versionName,
            appStoreID: appStoreID,
            releaseNotes: notes,
            force: force
        )
    }

    // MARK: - URL shape

    func testStoreURLHasTheCountrylessShape() throws {
        let url = try XCTUnwrap(UpdateLauncher.storeURL(for: info()))

        XCTAssertEqual(url.absoluteString, "https://apps.apple.com/app/id1234567890")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "apps.apple.com")
        XCTAssertEqual(url.path, "/app/id1234567890")
        XCTAssertNil(url.query)
        // No storefront segment (`/cn/app/...`): the country-less form redirects to the user's own
        // storefront, and a pinned one sends some users to a page that cannot install the app.
        XCTAssertFalse(url.path.contains("/cn/"))
    }

    func testLauncherAndUpdateInfoAgree() throws {
        // `UpdateLauncher` exists so no call site hand-writes the URL; it must stay the single source.
        let subject = info(appStoreID: "987654321")
        XCTAssertEqual(UpdateLauncher.storeURL(for: subject), subject.storeURL)
    }

    func testUnusableStoreIDsProduceNoURL() {
        // A URL like `…/id0` or `…/idabc` parses fine and opens a 404 — and for a forced update that
        // page is the user's only way out of the prompt. No URL is the honest answer.
        let unusable = ["0", "000", "", " ", "abc", "-1", "+1234567890", " 1234567890", "1234567890 ",
                        "1234567890/evil", "١٢٣٤٥", "999999999999999999999"]

        for id in unusable {
            let subject = info(appStoreID: id)
            XCTAssertNil(UpdateLauncher.storeURL(for: subject), "appStoreID \(id.debugDescription) must not yield a URL")
            XCTAssertNil(subject.storeURL)
        }
    }

    // MARK: - Prompt copy

    func testOptionalUpdateOffersLater() {
        let text = UpdatePromptText.make(for: info(notes: "Fixes a rotation crash."))

        XCTAssertEqual(text.title, "Update available")
        XCTAssertEqual(text.primaryAction, "Update")
        XCTAssertEqual(text.secondaryAction, "Later")
        XCTAssertTrue(text.body.contains("1.4.0"))
        XCTAssertTrue(text.body.contains("Fixes a rotation crash."))
    }

    func testForcedUpdateHasNoEscapeHatch() {
        let text = UpdatePromptText.make(for: info(force: true))

        XCTAssertEqual(text.title, "Update required")
        XCTAssertEqual(text.primaryAction, "Update")
        XCTAssertNil(text.secondaryAction, "a forced update must not render a dismiss button")
    }

    func testTheForcedFlagCanBeOverriddenForAHostThatDecidesLater() {
        // A staged rollout can arrive as `force: false` and still be escalated by the host, and the
        // reverse (a server-flagged update the host decides to soften) must be expressible too.
        let escalated = UpdatePromptText.make(for: info(force: false), isForced: true)
        XCTAssertEqual(escalated.title, "Update required")
        XCTAssertNil(escalated.secondaryAction)

        let softened = UpdatePromptText.make(for: info(force: true), isForced: false)
        XCTAssertEqual(softened.title, "Update available")
        XCTAssertEqual(softened.secondaryAction, "Later")
    }

    func testEmptyReleaseNotesStillProduceReadableCopy() {
        for blank in ["", "   ", "\n\n", " \n\t "] {
            XCTAssertEqual(
                UpdatePromptText.make(for: info(notes: blank)).body,
                "Version 1.4.0 is available."
            )
        }
    }

    func testReleaseNotesAreTrimmedButInternalLineBreaksSurvive() {
        // The notes are rendered by `Text`, which needs the publisher's line breaks; only the outer
        // whitespace is dropped, otherwise the block gains a blank line at each end.
        let text = UpdatePromptText.make(for: info(notes: "  • one\n• two\n\n• three  "))

        XCTAssertEqual(text.body, "Version 1.4.0 is available.\n\n• one\n• two\n\n• three")
    }

    func testReleaseNotesAreRenderedVerbatimIncludingEmojiAndMarkup() {
        let notes = "🎉 Emoji & <b>markup</b> — “smart quotes”"
        let text = UpdatePromptText.make(for: info(notes: notes))

        XCTAssertTrue(text.body.hasSuffix(notes), "no escaping, no sanitizing, no truncation")
    }

    func testTheStoreIDNeverLeaksIntoTheCopy() {
        let text = UpdatePromptText.make(for: info(appStoreID: "1234567890"))

        XCTAssertFalse(text.body.contains("1234567890"))
        XCTAssertFalse(text.title.contains("1234567890"))
    }

    func testAnEmptyVersionNameStillProducesTheUpdateLine() {
        // The wire path cannot reach this (`UpdateConfigParser` rejects an empty `version_name`), so it
        // is a host hand-building `UpdateInfo`. Pinned: the prompt still names the version and keeps
        // its buttons, rather than rendering an empty body.
        let text = UpdatePromptText.make(for: info(versionName: ""))

        XCTAssertTrue(text.body.hasPrefix("Version"))
        XCTAssertTrue(text.body.hasSuffix("is available."))
        XCTAssertEqual(text.secondaryAction, "Later")
    }
}
