import XCTest
@testable import AppKitData
import AppKitCommon

final class UserDefaultsUserSettingsRepositoryTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "appkit-data-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testDefaultsAreReturnedForAFreshStore() {
        let repository = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        XCTAssertEqual(repository.current, .defaults)
        XCTAssertEqual(repository.current.themeMode, .system)
        XCTAssertFalse(
            repository.current.telemetryEnabled,
            "diagnostics are opt-in: a fresh install must not consent on the user's behalf",
        )
    }

    func testWriteIsReadBackFromASecondInstance() async {
        let first = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        await first.setThemeMode(.dark)
        await first.setTelemetryEnabled(false)

        // A second instance simulates the next launch — this is what proves the write actually hit
        // UserDefaults rather than only the in-memory cache.
        let second = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        XCTAssertEqual(second.current.themeMode, .dark)
        XCTAssertFalse(second.current.telemetryEnabled)
    }

    func testObserverReceivesCurrentValueThenChanges() async {
        let repository = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        let stream = repository.observe()
        var iterator = stream.makeAsyncIterator()

        let initial = await iterator.next()
        XCTAssertEqual(initial, .defaults)

        await repository.setNotificationsEnabled(false)
        let updated = await iterator.next()
        XCTAssertEqual(updated?.notificationsEnabled, false)
    }

    func testSnapshotRoundTrip() async {
        let repository = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        await repository.setConsentVersion(7)

        let snapshot = repository.exportSnapshot()
        let data = try! XCTUnwrap(snapshot.value)

        await repository.setConsentVersion(1)
        let restored = await repository.importSnapshot(data)
        XCTAssertEqual(restored.value?.consentVersion, 7)
        XCTAssertEqual(repository.current.consentVersion, 7)
    }

    func testImportRejectsGarbage() async {
        let repository = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        let result = await repository.importSnapshot(Data("nope".utf8))
        XCTAssertNil(result.value)
        XCTAssertEqual((result.error as? UserSettingsError)?.kind, .unsupportedSnapshot)
    }

    func testCorruptStoredBlobFallsBackToDefaults() async {
        defaults.set(Data("garbage".utf8), forKey: "settings")
        let repository = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        XCTAssertEqual(repository.current, .defaults)
    }
}
