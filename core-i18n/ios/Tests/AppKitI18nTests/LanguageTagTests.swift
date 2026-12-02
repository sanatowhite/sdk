import AppKitI18n
import XCTest

/// Parsing, normalization and the `matches` widening rule — the foundation every other type in this
/// module stands on. If any of these drift, language selection drifts with them, silently.
final class LanguageTagTests: XCTestCase {
    // MARK: - Parsing and normalization (invariant: normalized casing, no repair)

    func testParsesAndNormalizesTheMatrix() {
        let cases: [(input: String, raw: String, language: String, script: String?, region: String?)] = [
            ("en", "en", "en", nil, nil),
            ("en-US", "en-US", "en", nil, "US"),
            ("zh-Hans-CN", "zh-Hans-CN", "zh", "Hans", "CN"),
            ("pt-br", "pt-BR", "pt", nil, "BR"),
            ("zh-hans", "zh-Hans", "zh", "Hans", nil),
            ("es-419", "es-419", "es", nil, "419"),
            ("ckb", "ckb", "ckb", nil, nil),
        ]

        for expected in cases {
            let parsed = LanguageTag(raw: expected.input)
            XCTAssertNotNil(parsed, "\(expected.input) must parse")
            XCTAssertEqual(parsed?.raw, expected.raw)
            XCTAssertEqual(parsed?.language, expected.language)
            XCTAssertEqual(parsed?.script, expected.script)
            XCTAssertEqual(parsed?.region, expected.region)
        }
    }

    /// Casing is not cosmetic: `sr-latn-rs` and `SR-Latn-RS` must be the **same** value, or
    /// supported-list lookups would depend on how a config file happened to be typed.
    func testCasingIsCanonicalizedSoDifferentSpellingsAreEqual() {
        let mixed = tag("SR-latn-rs")
        XCTAssertEqual(mixed.raw, "sr-Latn-RS")
        XCTAssertEqual(mixed, tag("sr-Latn-RS"))
        XCTAssertEqual(mixed.script, "Latn")
        XCTAssertEqual(mixed.region, "RS")
    }

    func testTrimsSurroundingWhitespace() {
        XCTAssertEqual(LanguageTag(raw: "  zh-Hans-CN\n")?.raw, "zh-Hans-CN")
    }

    /// Variants and extensions are accepted but dropped: this layer only resolves
    /// language/script/region, exactly like `Locale.getLanguage()/getScript()/getCountry()` on the
    /// Android side.
    func testDropsVariantsExtensionsAndPrivateUse() {
        XCTAssertEqual(LanguageTag(raw: "de-CH-1901")?.raw, "de-CH")
        XCTAssertEqual(LanguageTag(raw: "en-US-u-ca-gregory")?.raw, "en-US")
        XCTAssertEqual(LanguageTag(raw: "zh-Hans-CN-x-private")?.raw, "zh-Hans-CN")
    }

    func testRejectsEmptyAndWhitespaceOnly() {
        XCTAssertNil(LanguageTag(raw: ""))
        XCTAssertNil(LanguageTag(raw: "   "))
        XCTAssertNil(LanguageTag(raw: "\n\t"))
    }

    /// `en--US` is the classic "joined an optional part with a separator" bug. Repairing it would
    /// turn a broken config into a silently different language.
    func testRejectsEmptySubtags() {
        XCTAssertNil(LanguageTag(raw: "en--US"))
        XCTAssertNil(LanguageTag(raw: "-en"))
        XCTAssertNil(LanguageTag(raw: "en-"))
    }

    func testRejectsOverlongTagsAndSubtags() {
        // 35 characters is BCP-47's ceiling: this one is legal …
        let longest = "en-Latn-US-1234-5678-9012-3456-7890"
        XCTAssertEqual(longest.count, 35)
        XCTAssertNotNil(LanguageTag(raw: longest))
        // … and one character more is not.
        XCTAssertNil(LanguageTag(raw: longest + "0"))
        // A single subtag above 8 characters is malformed even when the whole tag is short.
        XCTAssertNil(LanguageTag(raw: "en-abcdefghi"))
    }

    /// `_` is deliberately not accepted as a separator: `zh_CN` must fail on **both** platforms
    /// rather than resolve on one of them.
    func testRejectsNonAlphanumericSubtagsAndUnderscoreSeparator() {
        XCTAssertNil(LanguageTag(raw: "zh_CN"))
        XCTAssertNil(LanguageTag(raw: "en US"))
        XCTAssertNil(LanguageTag(raw: "en-US!"))
        XCTAssertNil(LanguageTag(raw: "en-US-"))
        XCTAssertNil(LanguageTag(raw: "日本語"))
    }

    func testRejectsDigitsOnlyAndDigitBearingLanguage() {
        XCTAssertNil(LanguageTag(raw: "1234"))
        XCTAssertNil(LanguageTag(raw: "en1"))
        XCTAssertNil(LanguageTag(raw: "1"))
    }

    /// Two scripts or two regions have no single answer, so they are rejected — never guessed at.
    /// This is what keeps `matches` from comparing "zh-Hant" against a tag that is also "Hans".
    func testRejectsSecondScriptOrRegion() {
        XCTAssertNil(LanguageTag(raw: "en-Latn-Hans"))
        XCTAssertNil(LanguageTag(raw: "en-US-GB"))
        XCTAssertNil(LanguageTag(raw: "en-US-Latn"))
        XCTAssertNil(LanguageTag(raw: "en-419-US"))
    }

    func testDescriptionAndRawValueAreTheNormalizedTag() {
        let parsed = tag("PT-br")
        XCTAssertEqual(parsed.description, "pt-BR")
        XCTAssertEqual(parsed.rawValue, "pt-BR")
        XCTAssertEqual("\(parsed)", "pt-BR")
    }

    // MARK: - matches() (invariant: widen only where the tag is silent)

    func testMatchesWidensAMissingScriptOrRegion() {
        XCTAssertTrue(tag("pt").matches(tag("pt-BR")))
        XCTAssertTrue(tag("pt-BR").matches(tag("pt")))
        XCTAssertTrue(tag("zh-Hans").matches(tag("zh-Hans-CN")))
        XCTAssertTrue(tag("zh-Hans-CN").matches(tag("zh-Hans")))
        XCTAssertTrue(tag("zh").matches(tag("zh-Hant-TW")))
    }

    func testMatchesRespectsScriptsAndRegionsWhenBothArePresent() {
        XCTAssertFalse(tag("zh-Hans-CN").matches(tag("zh-Hant-TW")))
        XCTAssertFalse(tag("pt-BR").matches(tag("pt-PT")))
        XCTAssertFalse(tag("sr-Latn").matches(tag("sr-Cyrl")))
        // Switching the script alone is enough to break the match …
        XCTAssertFalse(tag("zh-Hans-CN").matches(tag("zh-Hant-CN")))
        // … while a region the other tag does not state is still "any".
        XCTAssertFalse(tag("zh-Hans-CN").matches(tag("zh-Hans-TW")))
        XCTAssertTrue(tag("zh-Hans-CN").matches(tag("zh-Hans")))
    }

    func testNeverMatchesAcrossLanguages() {
        XCTAssertTrue(tag("en").matches(tag("en-GB"))) // same language, region differs only on one side
        XCTAssertFalse(tag("en").matches(tag("fr")))
        XCTAssertFalse(tag("pt-BR").matches(tag("es-BR")))
    }
}
