import XCTest

@testable import FeatureSettings

/// The "Check for updates" row, edge by edge.
///
/// The row is a pure mapping from `UpdateCheckState` + `SettingsTexts` to what the list draws, which
/// is why it is worth asserting precisely: the three ways this row goes wrong in production are a
/// failure that reads like success, a busy row that still accepts taps, and a `{version}` template
/// that ships an unresolved placeholder.
final class UpdateCheckRowEdgeCaseTests: XCTestCase {
    // MARK: - Failure must not look like success

    func testOnlyTheFailureStateIsMarkedAsFailure() {
        let states: [UpdateCheckState] = [
            .idle,
            .checking,
            .upToDate,
            .updateAvailable(versionName: "1.4.0"),
            .failed("offline"),
        ]

        let failing = states.filter { UpdateCheckRowModel(state: $0).isFailure }

        XCTAssertEqual(failing, [.failed("offline")], "exactly one state is a failure")
    }

    func testFailureAndUpToDateDifferInEveryVisibleChannel() {
        let failed = UpdateCheckRowModel(state: .failed("offline"))
        let upToDate = UpdateCheckRowModel(state: .upToDate)

        XCTAssertNotEqual(failed, upToDate)
        XCTAssertNotEqual(failed.subtitle, upToDate.subtitle)
        XCTAssertNotEqual(failed.isFailure, upToDate.isFailure)
        XCTAssertFalse(failed.subtitle?.isEmpty ?? true, "a failure with no explanation is a silent failure")
    }

    func testTheDiagnosticMessageItselfIsNotShownAsTheSubtitle() {
        // The message is for logs: it can be an English HTTP description or a JSON decoder dump, so the
        // row shows its own localized line instead.
        let model = UpdateCheckRowModel(state: .failed("HTTP 500 from https://example.com/update.json"))

        XCTAssertEqual(model.subtitle, "Couldn't check for updates.")
        XCTAssertTrue(model.isFailure)
    }

    // MARK: - Busy / tappable matrix

    func testOnlyTheCheckingStateBlocksATap() {
        let states: [UpdateCheckState] = [
            .idle,
            .checking,
            .upToDate,
            .updateAvailable(versionName: "1.4.0"),
            .failed("offline"),
        ]

        for state in states {
            let model = UpdateCheckRowModel(state: state)
            XCTAssertEqual(model.isEnabled, state != .checking, "wrong tappability for \(state)")
            XCTAssertEqual(model.isBusy, state == .checking, "wrong busy flag for \(state)")
        }
    }

    func testTheRowTitleNeverChangesWithTheState() {
        // The state is carried by the subtitle and the busy flag; a row that renames itself mid-check
        // is what makes a settings list look like it lost the item.
        let titles = Set(
            [UpdateCheckState.idle, .checking, .upToDate, .updateAvailable(versionName: "2.0"), .failed("x")]
                .map { UpdateCheckRowModel(state: $0).title }
        )

        XCTAssertEqual(titles, Set(["Check for updates"]))
    }

    // MARK: - The `{version}` template

    func testEveryPlaceholderIsSubstituted() {
        var texts = SettingsTexts.default
        texts.updateAvailableTemplate = "{version} ist verfügbar ({version})"

        XCTAssertEqual(texts.updateAvailableText(versionName: "3.0"), "3.0 ist verfügbar (3.0)")
        XCTAssertEqual(UpdateCheckRowModel(state: .updateAvailable(versionName: "3.0"), texts: texts).subtitle,
                       "3.0 ist verfügbar (3.0)")
    }

    func testATemplateWithoutAPlaceholderIsLeftAlone() {
        var texts = SettingsTexts.default
        texts.updateAvailableTemplate = "A new version is available."

        let model = UpdateCheckRowModel(state: .updateAvailable(versionName: "3.0"), texts: texts)

        XCTAssertEqual(model.subtitle, "A new version is available.")
    }

    func testAnEmptyVersionNameLeavesNoPlaceholderBehind() {
        // Nothing may resolve to a literal "{version}" in the UI; an empty name is a host problem
        // (`UpdateConfigParser` rejects an empty `version_name`), not something the row invents.
        let model = UpdateCheckRowModel(state: .updateAvailable(versionName: ""))

        XCTAssertFalse(model.subtitle?.contains("{version}") ?? true)
        XCTAssertFalse(model.isFailure)
        XCTAssertTrue(model.isEnabled)
    }

    func testAnEmptyTemplateYieldsAnEmptySubtitleRatherThanCrashing() {
        var texts = SettingsTexts.default
        texts.updateAvailableTemplate = ""

        let model = UpdateCheckRowModel(state: .updateAvailable(versionName: "3.0"), texts: texts)

        XCTAssertEqual(model.subtitle, "")
    }

    // MARK: - The trigger rule this module can assert

    func testTheRowIsAManualTriggerAndThereforeNeverPreflighted() {
        // `AutoCheckPolicy` allows one *automatic* check per calendar day. If the row were treated as
        // automatic, tapping it after the app's own launch check would do nothing until midnight.
        let manual = UpdateCheckTrigger.manual
        XCTAssertFalse(manual.isThrottled)
        XCTAssertFalse(manual.requiresPolicyPreflight)

        let automatic = UpdateCheckTrigger.automatic
        XCTAssertTrue(automatic.isThrottled)
        XCTAssertTrue(automatic.requiresPolicyPreflight)
        XCTAssertNotEqual(manual, automatic)
    }

    func testTheRowIsOnlyPresentWhenTheHostSuppliesAChecker() {
        // No checker -> no row: the "check for updates" entry point must never exist as a dead button.
        XCTAssertFalse(SettingsCatalog.rows(showsUpdateCheck: false).contains { $0.kind == .checkForUpdates })
        XCTAssertTrue(SettingsCatalog.rows(showsUpdateCheck: true).contains { $0.kind == .checkForUpdates })
    }
}
