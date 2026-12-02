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
    ///
    /// `nil` when `appStoreID` is not a usable id (see `isUsableAppStoreID(_:)`). An id of `0` or
    /// `"abc"` still builds a perfectly valid `URL` that opens a page where the app cannot be
    /// installed, so returning `nil` is the only honest answer — and for a `force: true` release that
    /// prompt is the user's only way forward.
    public var storeURL: URL? {
        guard UpdateInfo.isUsableAppStoreID(appStoreID) else { return nil }
        return URL(string: "https://apps.apple.com/app/id\(appStoreID)")
    }

    /// Digits only, and greater than zero.
    ///
    /// Not just `Int(raw).map { $0 > 0 }`: `Int("+1234567890")` and `Int("-1")` both succeed, and an
    /// over-long id overflows to `nil` — so the digit check has to be explicit. Both the parser and
    /// `storeURL` use this, so the wire contract and the URL builder cannot disagree about "usable".
    static func isUsableAppStoreID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        guard let value = Int(raw) else { return false }
        return value > 0
    }
}

/// `Sendable` because every payload is a value type: `UpdateInfo` is already `Sendable` and the
/// error case only carries a `String`. A host running `check()` from an actor or a
/// `Task.detached` then needs no `@unchecked` wrapper of its own.
public enum UpdateResult: Equatable, Sendable {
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
        guard UpdateInfo.isUsableAppStoreID(config.appStoreID) else {
            // Empty, `0`, `abc`, `+123…`, `123…/evil` … all of them would build a URL that opens a
            // page where the app cannot be installed. Rejecting the document turns that into the
            // row's "couldn't check" state instead of a prompt with a dead primary action.
            throw UpdateCheckerError.malformedConfig("app_store_id is not a usable App Store id")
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

/// `Sendable`: every case's payload is a `String`, so the error can be thrown out of one
/// isolation domain and inspected in another.
public enum UpdateCheckerError: Error, LocalizedError, Sendable {
    case malformedConfig(String)
    case fetchFailed(String)

    /// The config document is not reachable over TLS. Mirrors Android's `UpdateUrlPolicy`: an
    /// update source that can be rewritten in transit can also rewrite the version it announces.
    case insecureConfigURL(String)

    public var errorDescription: String? {
        switch self {
        case let .malformedConfig(detail): return "Update config is malformed: \(detail)"
        case let .fetchFailed(detail): return "Update config could not be fetched: \(detail)"
        case let .insecureConfigURL(url):
            return "configURL must be an https url, refusing \(url)"
        }
    }
}
