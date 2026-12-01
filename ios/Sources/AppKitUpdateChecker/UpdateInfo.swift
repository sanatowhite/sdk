import Foundation

/// What the update server says about the latest release.
///
/// Mirrors Android `:updatechecker`'s `UpdateInfo`, with the delivery mechanism changed: iOS
/// cannot install an APK, so instead of `apkUrl` + `sha256` the payload carries the App Store
/// app id and the checker hands the user to the Store. That is the only correct way to ship
/// an update on iOS — anything else (an enterprise manifest install, a sideload) either
/// violates the App Store rules or requires an MDM the SDK must not assume.
public struct UpdateInfo: Equatable, Sendable {
    /// Monotonic build number (`CFBundleVersion` of the remote release).
    public let versionCode: Int
    /// Marketing version (`CFBundleShortVersionString`) of the remote release.
    public let versionName: String
    /// App Store numeric id, used to build the store URL.
    public let appStoreID: String
    public let releaseNotes: String
    /// When `true` the UI must not offer "later".
    public let force: Bool
    /// Minimum OS the release supports — informational; the Store enforces it.
    public let minimumOSVersion: String?

    public init(
        versionCode: Int,
        versionName: String,
        appStoreID: String,
        releaseNotes: String = "",
        force: Bool = false,
        minimumOSVersion: String? = nil
    ) {
        self.versionCode = versionCode
        self.versionName = versionName
        self.appStoreID = appStoreID
        self.releaseNotes = releaseNotes
        self.force = force
        self.minimumOSVersion = minimumOSVersion
    }

    /// `https://apps.apple.com/app/id<id>`.
    ///
    /// The country-less form deliberately redirects to the user's own storefront, which is
    /// what you want from an in-app prompt; pinning a storefront would send some users to a
    /// page that cannot install the app.
    public var storeURL: URL? {
        URL(string: "https://apps.apple.com/app/id\(appStoreID)")
    }
}

public enum UpdateResult: Equatable {
    case available(UpdateInfo)
    case upToDate
    /// The message is for logging/diagnostics — UI shows its own localized copy.
    case error(String)
}

/// JSON payload the config endpoint returns. Kept separate from `UpdateInfo` because the wire
/// contract must be tolerant: unknown keys are ignored and missing optional keys default,
/// which is what lets the server add a field without every shipped client breaking.
struct UpdateConfig: Decodable {
    let versionCode: Int
    let versionName: String
    let appStoreID: String
    let releaseNotes: String?
    let force: Bool?
    let minimumOSVersion: String?

    enum CodingKeys: String, CodingKey {
        case versionCode
        case versionName
        case appStoreID = "app_store_id"
        case releaseNotes = "release_notes"
        case force
        case minimumOSVersion = "minimum_os_version"
    }
}

enum UpdateConfigParser {
    static func parse(_ data: Data) throws -> UpdateInfo {
        let config = try JSONDecoder().decode(UpdateConfig.self, from: data)
        guard !config.appStoreID.isEmpty else {
            throw UpdateCheckerError.malformedConfig("app_store_id is empty")
        }
        guard !config.versionName.isEmpty else {
            throw UpdateCheckerError.malformedConfig("version_name is empty")
        }
        return UpdateInfo(
            versionCode: config.versionCode,
            versionName: config.versionName,
            appStoreID: config.appStoreID,
            releaseNotes: config.releaseNotes ?? "",
            force: config.force ?? false,
            minimumOSVersion: config.minimumOSVersion
        )
    }
}

public enum UpdateCheckerError: Error, LocalizedError {
    case malformedConfig(String)
    case fetchFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .malformedConfig(detail): return "Update config is malformed: \(detail)"
        case let .fetchFailed(detail): return "Update config could not be fetched: \(detail)"
        }
    }
}
