import AppKitCommon
import AppKitI18n
import XCTest

/// `DefaultsLanguageApplier` — the one built-in implementation of the apply step, and the place
/// where "we saved it" and "it is live" are deliberately kept apart.
final class DefaultsLanguageApplierTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    /// A key of this test's own.
    ///
    /// The applier defaults to `AppleLanguages`, which also exists in `NSGlobalDomain` on a real
    /// machine — and `UserDefaults(suiteName:)` reads *through* to the global domain, so
    /// `object(forKey: "AppleLanguages")` would answer with the host's own setting instead of "did
    /// this test write anything?". The default key is asserted separately, once.
    private let key = "AppKitI18nTestAppleLanguages"

    override func setUp() {
        super.setUp()
        // Never the real preferences domain: the host's own settings must not be touched by a test.
        //
        // One fixed suite name rather than a fresh UUID per test: cfprefsd leaves an (empty) plist
        // behind for every suite name it ever sees, so a UUID per test would litter
        // `~/Library/Preferences` with one file per run. `setUp` clears it, which is what keeps the
        // test methods isolated from each other.
        suiteName = "AppKitI18nTests.DefaultsLanguageApplier"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = ""
        super.tearDown()
    }

    /// The documented mechanism, spelled out: this is iOS's `AppleLanguages` key, not a private one.
    func testUsesTheDocumentedAppleLanguagesKey() {
        XCTAssertEqual(DefaultsLanguageApplier.defaultKey, "AppleLanguages")
    }

    func testWritesAppleLanguagesAndReportsRelaunchRequired() async {
        let applier = DefaultsLanguageApplier(defaults: defaults, key: key)

        let first = await applier.apply("pt-BR")

        XCTAssertEqual((first.error as? I18nError)?.kind, .relaunchRequired)
        XCTAssertEqual(defaults.stringArray(forKey: key), ["pt-BR"])

        // A second choice replaces the single-element preference list rather than appending to it.
        _ = await applier.apply("zh-Hans")
        XCTAssertEqual(defaults.stringArray(forKey: key), ["zh-Hans"])
    }

    func testWritingNormalizesTheTag() async {
        let applier = DefaultsLanguageApplier(defaults: defaults, key: key)
        _ = await applier.apply("PT-br")
        XCTAssertEqual(defaults.stringArray(forKey: key), ["pt-BR"])
    }

    func testNilRemovesTheKeySoTheNextLaunchFollowsTheSystem() async {
        let applier = DefaultsLanguageApplier(defaults: defaults, key: key)
        _ = await applier.apply("pt-BR")

        let cleared = await applier.apply(nil)

        XCTAssertEqual((cleared.error as? I18nError)?.kind, .relaunchRequired)
        XCTAssertNil(defaults.object(forKey: key))
    }

    /// An unparseable tag is an operational error, not "restart to apply": writing it would poison
    /// the next launch with a language the OS cannot read.
    func testInvalidTagIsRejectedWithoutWriting() async {
        let applier = DefaultsLanguageApplier(defaults: defaults, key: key)

        let result = await applier.apply("zh_CN")

        XCTAssertEqual((result.error as? I18nError)?.kind, .invalidLanguageTag)
        XCTAssertNil(defaults.object(forKey: key))
    }

    /// End to end through the facade: the preference is stored, the resolution changes, and the
    /// caller is told — truthfully — that the running process did not switch.
    func testFacadeStoresThePreferenceAndReportsRelaunchRequired() async {
        let store = RecordingLanguageStore()
        let preference = LanguagePreference(
            supported: ["en", "pt-BR"],
            defaultTag: "en",
            store: store,
            applier: DefaultsLanguageApplier(defaults: defaults, key: key),
            systemPreferences: { ["en-US"] }
        )

        let result = await preference.setOverride("pt-BR")

        XCTAssertEqual((result.error as? I18nError)?.kind, .relaunchRequired)
        XCTAssertEqual(store.snapshot, "pt-BR")
        XCTAssertEqual(preference.currentValue, ResolvedLanguage(tag: tag("pt-BR"), source: .userOverride))
        XCTAssertEqual(defaults.stringArray(forKey: key), ["pt-BR"])
    }
}
