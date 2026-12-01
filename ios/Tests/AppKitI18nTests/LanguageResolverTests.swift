import AppKitI18n
import XCTest

/// The resolution matrix — every step of "override → system list in order → app default", plus the
/// guarantee that the answer is always a tag this build ships.
final class LanguageResolverTests: XCTestCase {
    private func makeResolver() -> LanguageResolver {
        LanguageResolver(
            supported: ["en", "pt-BR", "zh-Hans", "sr-Latn"],
            defaultTag: "en"
        )
    }

    // MARK: - Override

    func testOverrideWinsOverTheSystemList() {
        let resolved = makeResolver().resolve(
            systemPreferences: ["zh-Hans-CN", "en"],
            override: "pt-BR"
        )
        XCTAssertEqual(resolved, ResolvedLanguage(tag: tag("pt-BR"), source: .userOverride))
    }

    /// **An override is never widened.** A user who asks for `pt` in a build that ships only
    /// `pt-BR` did not choose Brazil; answering with `pt-BR` would pretend to honour a choice that
    /// was never offered. The system list decides instead, and `Source` has no
    /// `userOverrideDegraded` case because that situation cannot arise.
    func testOverrideNeverDegrades() {
        let resolver = makeResolver()

        let widenedWouldHaveBeen = resolver.resolve(systemPreferences: ["en"], override: "pt")
        XCTAssertEqual(widenedWouldHaveBeen, ResolvedLanguage(tag: tag("en"), source: .systemExact))
        XCTAssertNotEqual(widenedWouldHaveBeen.source, .userOverride)

        // Exact spelling and canonical casing are the same tag; a script/region the build does not
        // ship is not.
        XCTAssertEqual(
            resolver.resolve(systemPreferences: [], override: "PT-br"),
            ResolvedLanguage(tag: tag("pt-BR"), source: .userOverride)
        )
        XCTAssertEqual(
            resolver.resolve(systemPreferences: [], override: "zh"),
            ResolvedLanguage(tag: tag("en"), source: .appDefault)
        )
    }

    func testSupportsMeansExactMembership() {
        let resolver = makeResolver()
        XCTAssertTrue(resolver.supports(tag("pt-BR")))
        XCTAssertFalse(resolver.supports(tag("pt")), "widening is not support")
        XCTAssertFalse(resolver.supports(tag("zh-Hans-CN")), "different region is not support")
    }

    func testUnsupportedOverrideFallsBackToTheSystemList() {
        let resolved = makeResolver().resolve(
            systemPreferences: ["zh-Hans-CN"],
            override: "fr-FR"
        )
        XCTAssertEqual(resolved, ResolvedLanguage(tag: tag("zh-Hans"), source: .systemDegraded))
    }

    /// A malformed override is treated as absent here; the facade is where it is *rejected*. The
    /// pure function stays total so it can be called from anywhere without a `Result`.
    func testMalformedOverrideFallsBackToTheSystemList() {
        let resolved = makeResolver().resolve(systemPreferences: ["sr-Latn-RS"], override: "!!")
        XCTAssertEqual(resolved, ResolvedLanguage(tag: tag("sr-Latn"), source: .systemDegraded))
    }

    // MARK: - System list

    /// The system list is an ordering, not a set: a later, more specific preference never outranks
    /// an earlier one. Anything else means the app ignores the user's first choice.
    func testFirstSupportedSystemPreferenceBeatsALaterMoreSpecificOne() {
        let resolver = makeResolver()

        let degraded = resolver.resolve(systemPreferences: ["pt", "en-US"], override: nil)
        XCTAssertEqual(degraded, ResolvedLanguage(tag: tag("pt-BR"), source: .systemDegraded))

        let exact = resolver.resolve(systemPreferences: ["sr-Latn", "en"], override: nil)
        XCTAssertEqual(exact, ResolvedLanguage(tag: tag("sr-Latn"), source: .systemExact))
    }

    func testExactMatchIsReportedAsSystemExact() {
        let resolved = makeResolver().resolve(systemPreferences: ["fr", "en-US", "zh-Hans"], override: nil)
        // `fr` is unsupported, `en-US` matches `en` only by widening — but it comes first, so the
        // system order decides, and the result is the degraded `en`, not the exact `zh-Hans`.
        XCTAssertEqual(resolved, ResolvedLanguage(tag: tag("en"), source: .systemDegraded))

        let exactOnly = makeResolver().resolve(systemPreferences: ["fr", "en"], override: nil)
        XCTAssertEqual(exactOnly, ResolvedLanguage(tag: tag("en"), source: .systemExact))
    }

    func testNothingMatchesFallsBackToTheAppDefault() {
        let resolver = makeResolver()
        XCTAssertEqual(
            resolver.resolve(systemPreferences: ["fr", "de"], override: nil),
            ResolvedLanguage(tag: tag("en"), source: .appDefault)
        )
        XCTAssertEqual(
            resolver.resolve(systemPreferences: [], override: nil),
            ResolvedLanguage(tag: tag("en"), source: .appDefault)
        )
        XCTAssertEqual(
            resolver.resolve(systemPreferences: ["", "  "], override: ""),
            ResolvedLanguage(tag: tag("en"), source: .appDefault)
        )
    }

    /// The module's headline guarantee, checked over every combination that matters rather than
    /// over one happy path: an unsupported answer means the UI renders with a locale whose strings
    /// do not exist.
    func testResolvedTagIsNeverUnsupported() {
        let resolver = makeResolver()
        let preferences: [[String]] = [
            [], ["fr"], ["de-CH", "it"], ["pt"], ["pt-PT"], ["zh"], ["zh-Hant-TW"], ["sr"],
            ["en-Latn"], ["ja-JP", "ko"], ["not a tag"], ["pt-br"],
        ]
        let overrides: [String?] = [nil, "", "fr", "xx", "pt", "zh-Hant", "ja"]

        for preferencesList in preferences {
            for override in overrides {
                let resolved = resolver.resolve(
                    systemPreferences: preferencesList,
                    override: override
                )
                XCTAssertTrue(
                    resolver.supported.contains(resolved.tag),
                    "\(preferencesList) / override \(override ?? "nil") resolved to unsupported \(resolved.tag.raw)"
                )
            }
        }
    }

    // MARK: - Construction

    /// A `defaultTag` the build does not ship is clamped to the first supported tag: a typo in the
    /// composition root costs a fallback, not a launch crash, and "never unsupported" stays true.
    func testUnshippedDefaultTagIsClampedToTheFirstSupportedTag() {
        let resolver = LanguageResolver(supported: ["zh-Hant", "pt-BR"], defaultTag: "pt")
        XCTAssertEqual(resolver.defaultTag, tag("zh-Hant"))
        XCTAssertEqual(
            resolver.resolve(systemPreferences: [], override: nil),
            ResolvedLanguage(tag: tag("zh-Hant"), source: .appDefault)
        )
    }

    func testShippedDefaultTagIsKept() {
        let resolver = LanguageResolver(supported: ["en", "pt-BR"], defaultTag: "PT-br")
        XCTAssertEqual(resolver.defaultTag, tag("pt-BR"))
    }

    /// Typos must not take down launch, but they must not vanish either: the host's own test can
    /// assert this list is empty, which is what turns "we ship six languages" into a check.
    func testUnparseableSupportedEntriesAreReportedNotFatal() {
        let resolver = LanguageResolver(
            supported: ["en", "zh_CN", "EN", "pt-BR", "日本語"],
            defaultTag: "en"
        )
        XCTAssertEqual(resolver.supported.map(\.raw), ["en", "pt-BR"])
        XCTAssertEqual(resolver.rejectedSupported, ["zh_CN", "日本語"])
    }

    /// `pt-BR` is not `pt`: a build shipping only `pt-PT` must not answer a `pt-BR` request.
    func testRegionIsRespectedWhenBothSidesSpecifyOne() {
        let resolver = LanguageResolver(supported: ["pt-PT", "en"], defaultTag: "en")
        XCTAssertEqual(
            resolver.resolve(systemPreferences: ["pt-BR"], override: nil),
            ResolvedLanguage(tag: tag("en"), source: .appDefault)
        )
    }
}
