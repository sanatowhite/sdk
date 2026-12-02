import AppKitI18n
import XCTest

/// Layout direction. Wrong here means a mirrored, unreadable screen for every RTL user, so each rule
/// (script wins, language decides otherwise, region never matters) has its own case.
final class RightToLeftTests: XCTestCase {
    func testRightToLeftLanguages() {
        for raw in ["ar", "he", "fa", "ur", "ar-EG", "he-IL", "fa-IR", "ur-PK", "ps", "sd", "dv", "ckb", "ug", "yi"] {
            XCTAssertTrue(RightToLeft.isRightToLeft(tag(raw)), "\(raw) must be right-to-left")
        }
    }

    func testLeftToRightLanguages() {
        for raw in ["en", "en-US", "de-DE", "fr", "ja-JP", "zh-Hans-CN", "ru", "hi", "th"] {
            XCTAssertFalse(RightToLeft.isRightToLeft(tag(raw)), "\(raw) must be left-to-right")
        }
    }

    /// An explicit script decides **in both directions**: the tag itself says which script is being
    /// written, and a language does not have a direction — a script does.
    func testExplicitScriptWinsOverTheLanguage() {
        XCTAssertTrue(RightToLeft.isRightToLeft(tag("az-Arab")))
        XCTAssertTrue(RightToLeft.isRightToLeft(tag("en-Arab")))
        XCTAssertFalse(RightToLeft.isRightToLeft(tag("az-Latn")))
        XCTAssertFalse(RightToLeft.isRightToLeft(tag("ar-Latn")))
        XCTAssertFalse(RightToLeft.isRightToLeft(tag("fa-Latn")))
        XCTAssertFalse(RightToLeft.isRightToLeft(tag("ku-Latn")))
        XCTAssertTrue(RightToLeft.isRightToLeft(tag("ku-Arab")))
    }

    func testRegionNeverMatters() {
        XCTAssertEqual(
            RightToLeft.isRightToLeft(tag("ar")),
            RightToLeft.isRightToLeft(tag("ar-EG"))
        )
        XCTAssertEqual(
            RightToLeft.isRightToLeft(tag("he")),
            RightToLeft.isRightToLeft(tag("he-US"))
        )
    }

    /// Languages whose *modern default* script is Latin/Gurmukhi are not RTL just because a
    /// neighbour is written in Arabic script — they become RTL only through an explicit script.
    func testLanguagesWithNonRtlDefaultScriptsAreNotRightToLeft() {
        for raw in ["az", "ku", "pa", "ha", "ms", "sw"] {
            XCTAssertFalse(RightToLeft.isRightToLeft(tag(raw)), "\(raw) is not right-to-left by default")
        }
    }

    /// Pre-1989 ISO 639 codes still appear in stale configs and device settings.
    func testLegacyHebrewAndYiddishCodesAreRightToLeft() {
        XCTAssertTrue(RightToLeft.isRightToLeft(tag("iw")))
        XCTAssertTrue(RightToLeft.isRightToLeft(tag("ji")))
    }
}
