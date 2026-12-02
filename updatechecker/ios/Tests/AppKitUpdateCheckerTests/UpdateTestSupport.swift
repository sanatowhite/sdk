import Foundation
import XCTest

@testable import AppKitUpdateChecker

/// A `ConfigFetcher` that returns a canned payload (or a canned error) and remembers how often it
/// was asked. No network, no `URLSession`.
final class CannedConfigFetcher: ConfigFetcher {
    private let result: Result<Data, any Error>
    private(set) var fetchCount = 0
    private(set) var requestedURLs: [URL] = []

    init(data: Data) {
        result = .success(data)
    }

    init(error: any Error) {
        result = .failure(error)
    }

    func fetch(_ url: URL) async throws -> Data {
        fetchCount += 1
        requestedURLs.append(url)
        return try result.get()
    }
}

/// The installed build, as a value. `BundleCurrentVersionReader` is the production implementation;
/// a test must never depend on the test host's own `CFBundleVersion`.
final class FixedVersionReader: CurrentVersionReader {
    var versionCode: Int
    var versionName: String

    init(versionCode: Int, versionName: String) {
        self.versionCode = versionCode
        self.versionName = versionName
    }
}

/// Builds the wire document the config endpoint serves.
///
/// Built through `JSONSerialization` rather than string interpolation on purpose: release notes
/// carrying quotes, newlines or emoji would otherwise need hand-escaped JSON, and a broken escape
/// makes the test assert "my fixture is invalid" instead of the behaviour under test.
enum UpdatePayload {
    /// A computed property, not `static let`: `[String: Any]` is not `Sendable`, so a stored
    /// global of that type is rejected under Swift 6. Each access builds a fresh dictionary,
    /// which is what the callers want anyway (`json(_:dropping:)` mutates its copy).
    static var requiredFields: [String: Any] {
        [
            "versionCode": 43,
            "versionName": "1.4.0",
            "app_store_id": "1234567890",
        ]
    }

    static func json(
        _ overrides: [String: Any] = [:],
        dropping keys: [String] = []
    ) throws -> Data {
        var object = requiredFields
        object.merge(overrides) { _, new in new }
        for key in keys {
            object.removeValue(forKey: key)
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func raw(_ string: String) -> Data {
        Data(string.utf8)
    }
}

extension XCTestCase {
    /// A checker wired to `data`, with everything else injected: fixed installed version, in-memory
    /// skip store and an `AutoCheckPolicy` that never reads the real clock or real defaults.
    func makeChecker(
        data: Data,
        currentVersionCode: Int = 42,
        currentVersionName: String = "1.3.0",
        skippedVersionStore: any SkippedVersionStore = InMemorySkippedVersionStore(),
        autoCheckPolicy: AutoCheckPolicy? = nil,
        fetcher: (any ConfigFetcher)? = nil
    ) -> UpdateChecker {
        UpdateChecker(
            configURL: URL(string: "https://example.com/ios-update.json")!,
            fetcher: fetcher ?? CannedConfigFetcher(data: data),
            currentVersionReader: FixedVersionReader(
                versionCode: currentVersionCode,
                versionName: currentVersionName
            ),
            skippedVersionStore: skippedVersionStore,
            autoCheckPolicy: autoCheckPolicy ?? AutoCheckPolicy(
                store: InMemoryAutoCheckStore(),
                calendar: Calendar(identifier: .gregorian),
                now: { Date(timeIntervalSince1970: 1_772_899_140) }
            )
        )
    }
}
