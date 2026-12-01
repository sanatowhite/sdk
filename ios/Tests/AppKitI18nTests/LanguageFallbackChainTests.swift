import AppKitI18n
import XCTest

/// `fallbackChain` — "what did we look for, in what order?". A diagnostics/log surface, not the
/// answer (that is `resolve`), so the tests pin the ordering rules and legality, and tie the two
/// functions together so they cannot drift.
final class LanguageFallbackChainTests: XCTestCase {
    private let resolver = LanguageResolver(
        supported: ["en", "pt-BR", "zh-Hans", "sr-Latn"],
        defaultTag: "en"
    )

    func testChainIsTheTrialOrderOverrideThenSystemThenDefault() {
        let chain = resolver.fallbackChain(
            systemPreferences: ["fr", "pt-BR"],
            override: "zh-Hant"
        )
        XCTAssertEqual(chain, ["zh-Hant", "fr", "pt-BR", "en"])
    }

    /// Malformed entries can never be "tried", and a duplicate is not a second attempt.
    func testChainDropsMalformedEntriesAndDeduplicates() {
        let chain = resolver.fallbackChain(
            systemPreferences: ["zh_CN", "en", "EN", "!!"],
            override: "en-US"
        )
        XCTAssertEqual(chain, ["en-US", "en"])
    }

    func testChainAlwaysEndsWithTheAppDefault() {
        let chain = resolver.fallbackChain(systemPreferences: [], override: nil)
        XCTAssertEqual(chain, ["en"])
        XCTAssertEqual(chain.last, resolver.defaultTag.raw)
    }

    func testEveryElementIsALegalNormalizedTag() {
        let chain = resolver.fallbackChain(
            systemPreferences: ["SR-latn-rs", "pt", "  zh-hans  ", "es-419"],
            override: "PT-br"
        )
        for element in chain {
            XCTAssertNotNil(LanguageTag(raw: element), "\(element) is not a legal tag")
            XCTAssertEqual(LanguageTag(raw: element)?.raw, element, "\(element) is not normalized")
        }
        XCTAssertEqual(chain, ["pt-BR", "sr-Latn-RS", "pt", "zh-Hans", "es-419", "en"])
    }

    /// The chain and the resolution must agree: the element at the index `resolve` stopped on is
    /// the one that answers it. If this ever fails, the diagnostics line is lying about the app.
    func testChainPositionMatchesTheResolvingStep() {
        let preferences = ["fr", "de", "pt", "en"]
        let chain = resolver.fallbackChain(systemPreferences: preferences, override: nil)
        let resolved = resolver.resolve(systemPreferences: preferences, override: nil)

        XCTAssertEqual(chain, ["fr", "de", "pt", "en"])
        // `fr` and `de` are unsupported, `pt` widens to `pt-BR`: the app resolves at index 2.
        XCTAssertEqual(resolved.tag, tag("pt-BR"))
        XCTAssertEqual(resolved.source, .systemDegraded)
        XCTAssertEqual(LanguageTag(raw: chain[2])?.language, resolved.tag.language)
    }
}
