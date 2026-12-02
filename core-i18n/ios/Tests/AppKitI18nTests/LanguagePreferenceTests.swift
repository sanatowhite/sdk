import AppKitCommon
import AppKitI18n
import XCTest

/// The facade: validation, persistence, application, publication — and which of those is the truth
/// when they disagree.
final class LanguagePreferenceTests: XCTestCase {
    private let supported = ["en", "pt-BR", "zh-Hans"]

    private func makePreference(
        store: LanguageStore = InMemoryLanguageStore(),
        applier: LanguageApplier = NoOpLanguageApplier(),
        system: [String] = ["en-US"]
    ) -> LanguagePreference {
        LanguagePreference(
            supported: supported,
            defaultTag: "en",
            store: store,
            applier: applier,
            systemPreferences: { system }
        )
    }

    // MARK: - Reading

    func testCurrentDeliversTheResolutionImmediately() async {
        let preference = makePreference()
        let first = await firstElement(of: preference.current, timeoutMillis: 1_000)
        XCTAssertEqual(first, ResolvedLanguage(tag: tag("en"), source: .systemDegraded))
        XCTAssertEqual(preference.currentValue, first)
    }

    // MARK: - Rejected overrides change nothing

    func testUnsupportedOverrideFailsAndChangesNothing() async {
        let store = RecordingLanguageStore()
        let applier = RecordingLanguageApplier()
        let preference = makePreference(store: store, applier: applier)
        let before = preference.currentValue
        let probe = StreamProbe(preference.current)
        _ = await probe.next(timeoutMillis: 1_000)

        let result = await preference.setOverride("fr-FR")

        XCTAssertEqual((result.error as? I18nError)?.kind, .unsupportedLanguage)
        XCTAssertEqual(store.snapshot, nil, "nothing may be persisted")
        XCTAssertEqual(store.allWrites.count, 0, "the store must not even be written")
        XCTAssertEqual(applier.calls.count, 0, "the applier must not run")
        XCTAssertEqual(preference.currentValue, before)
        let emitted = await probe.next(timeoutMillis: 200)
        XCTAssertNil(emitted, "a rejected override must not emit")
    }

    func testMalformedOverrideFailsAndChangesNothing() async {
        let store = RecordingLanguageStore()
        let preference = makePreference(store: store)

        let result = await preference.setOverride("zh_CN")

        XCTAssertEqual((result.error as? I18nError)?.kind, .invalidLanguageTag)
        XCTAssertEqual((result.error as? I18nError)?.input, "zh_CN")
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("en"), source: .systemDegraded))
    }

    // MARK: - Accepted overrides

    func testSupportedOverridePersistsAppliesAndEmits() async {
        let store = RecordingLanguageStore()
        let applier = RecordingLanguageApplier()
        let preference = makePreference(store: store, applier: applier)
        let probe = StreamProbe(preference.current)
        _ = await probe.next(timeoutMillis: 1_000)

        let result = await preference.setOverride("pt-BR")

        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(store.snapshot, "pt-BR")
        XCTAssertEqual(applier.calls, ["pt-BR"])
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("pt-BR"), source: .userOverride))
        let emitted = await probe.next()
        XCTAssertEqual(emitted, ResolvedLanguage(tag: tag("pt-BR"), source: .userOverride))
    }

    /// An explicit choice is **never widened**: `pt` against a build shipping `pt-BR` is rejected
    /// rather than silently turned into a Brazil-specific choice.
    func testOverrideIsNeverWidenedToARegionalRelative() async {
        let store = RecordingLanguageStore()
        let applier = RecordingLanguageApplier()
        let preference = makePreference(store: store, applier: applier)

        let result = await preference.setOverride("pt")

        XCTAssertEqual((result.error as? I18nError)?.kind, .unsupportedLanguage)
        XCTAssertEqual((result.error as? I18nError)?.input, "pt")
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(applier.calls.count, 0)
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("en"), source: .systemDegraded))

        // The same tag is accepted once the build actually ships it.
        let shipping = LanguagePreference(
            supported: ["en", "pt"],
            defaultTag: "en",
            store: store,
            applier: applier,
            systemPreferences: { ["en-US"] }
        )
        let accepted = await shipping.setOverride("pt")
        XCTAssertTrue(accepted.isSuccess)
        XCTAssertEqual(store.snapshot, "pt")
    }

    /// The **normalized** tag is persisted (`PT-br` → `pt-BR`), so the store never holds two
    /// spellings of one choice.
    func testOverrideIsPersistedInNormalizedForm() async {
        let store = RecordingLanguageStore()
        let preference = makePreference(store: store)

        _ = await preference.setOverride("PT-br")

        XCTAssertEqual(store.snapshot, "pt-BR")
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("pt-BR"), source: .userOverride))
    }

    /// A region the build does not ship is not the same language either — `zh-Hans-CN` is not
    /// `zh-Hans`.
    func testOverrideWithAnUnshippedRegionIsRejected() async {
        let store = RecordingLanguageStore()
        let preference = makePreference(store: store)

        let result = await preference.setOverride("zh-Hans-CN")

        XCTAssertEqual((result.error as? I18nError)?.kind, .unsupportedLanguage)
        XCTAssertNil(store.snapshot)
    }

    func testClearingOverrideReturnsToTheSystemAndTheStoreSeesNil() async {
        let store = RecordingLanguageStore("pt-BR")
        let applier = RecordingLanguageApplier()
        let preference = makePreference(store: store, applier: applier)
        _ = await preference.load()
        XCTAssertEqual(preference.currentValue.source, .userOverride)

        let result = await preference.setOverride(nil)

        XCTAssertTrue(result.isSuccess)
        XCTAssertNil(store.snapshot, "clearing must write nil, not leave the old value")
        XCTAssertEqual(store.allWrites.count, 1)
        XCTAssertEqual(applier.calls, [nil])
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("en"), source: .systemDegraded))
    }

    /// The stored preference is the truth: a failing applier is reported **unchanged** and nothing is
    /// rolled back. Rolling back would mean the user's choice silently reverts at the next launch,
    /// which is the worse bug of the two.
    func testFailingApplierKeepsTheStoredPreference() async {
        let store = RecordingLanguageStore()
        let applier = RecordingLanguageApplier([.failure(I18nTestError.applyFailed)])
        let preference = makePreference(store: store, applier: applier)

        let result = await preference.setOverride("zh-Hans")

        XCTAssertEqual(result.error as? I18nTestError, .applyFailed)
        XCTAssertEqual(store.snapshot, "zh-Hans", "the preference is not rolled back")
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("zh-Hans"), source: .userOverride))
    }

    /// A second `setOverride` that resolves to the value already in effect (same tag **and** same
    /// source) is not a change, so it does not emit — a re-render per tap in a settings list is not
    /// free. Note the *first* call does emit, because the source changes from `systemExact` to
    /// `userOverride` and a settings screen renders "Following your device" vs "English": that is a
    /// visible change.
    func testRepeatedIdenticalOverrideDoesNotEmit() async {
        let preference = makePreference(system: ["en"])
        let probe = StreamProbe(preference.current)
        _ = await probe.next(timeoutMillis: 1_000)

        _ = await preference.setOverride("en")
        let firstEmission = await probe.next(timeoutMillis: 1_000)
        XCTAssertEqual(firstEmission, ResolvedLanguage(tag: tag("en"), source: .userOverride))

        let result = await preference.setOverride("en")
        XCTAssertTrue(result.isSuccess)

        let secondEmission = await probe.next(timeoutMillis: 200)
        XCTAssertNil(secondEmission)
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("en"), source: .userOverride))
    }

    // MARK: - Loading

    func testLoadAdoptsTheStoredPreferenceAndEmits() async {
        let store = RecordingLanguageStore("zh-Hans")
        let preference = makePreference(store: store)
        XCTAssertEqual(preference.currentValue.source, .systemDegraded, "before load: the system answer")

        let probe = StreamProbe(preference.current)
        _ = await probe.next(timeoutMillis: 1_000)

        let loaded = await preference.load()

        XCTAssertEqual(loaded, ResolvedLanguage(tag: tag("zh-Hans"), source: .userOverride))
        let emitted = await probe.next()
        XCTAssertEqual(emitted, ResolvedLanguage(tag: tag("zh-Hans"), source: .userOverride))
        XCTAssertEqual(store.reads, 1)
    }

    /// An unreadable (here: empty) store reads as "follow the system" — the safe direction.
    func testLoadWithAnEmptyStoreKeepsFollowingTheSystem() async {
        let preference = makePreference(store: NoLanguageStore(), system: ["pt-BR"])
        let loaded = await preference.load()
        XCTAssertEqual(loaded, ResolvedLanguage(tag: tag("pt-BR"), source: .systemExact))
    }
}
