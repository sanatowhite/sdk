import Foundation

/// Fetches the update config document.
///
/// `internal` on the Android side; `public` here because Swift access control makes a
/// module-internal protocol impossible to implement from a test target that lives in the same
/// package — and testability is exactly why the seam exists.
public protocol ConfigFetcher: AnyObject {
    func fetch(_ url: URL) async throws -> Data
}

/// Plain `URLSession` fetch. No third-party client, no retry — the same choice Android's
/// `HttpConfigFetcher` makes with bare `HttpURLConnection`: a zero-dependency `*Kit` must not
/// drag an HTTP stack along for one GET.
public final class URLSessionConfigFetcher: ConfigFetcher {
    private let session: URLSession
    private let timeout: TimeInterval

    public init(session: URLSession = .shared, timeout: TimeInterval = 15) {
        self.session = session
        self.timeout = timeout
    }

    public func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        // The config document changes with every release; a cached copy is the one bug that
        // makes an update prompt never appear.
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw UpdateCheckerError.fetchFailed("HTTP \(status)")
        }
        return data
    }
}

/// Reads the currently installed build.
public protocol CurrentVersionReader: AnyObject {
    var versionCode: Int { get }
    var versionName: String { get }
}

/// `Bundle`-backed reader — the iOS equivalent of Android's `PackageManager` read.
public final class BundleCurrentVersionReader: CurrentVersionReader {
    private let bundle: Bundle

    public init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    public var versionCode: Int {
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return Int(build) ?? 0
    }

    public var versionName: String {
        bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
}

/// Remembers "skip this version".
///
/// Semantics mirror Android's `UpdateCheckPrefs`: skipping suppresses that build **and older**,
/// but a strictly newer remote build prompts again. This is "skip this version", not "stop
/// checking".
public protocol SkippedVersionStore: AnyObject {
    var skippedVersionCode: Int? { get set }
}

public final class UserDefaultsSkippedVersionStore: SkippedVersionStore {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "io.sanato.appkit.update.skipped-version") {
        self.defaults = defaults
        self.key = key
    }

    public var skippedVersionCode: Int? {
        get {
            guard defaults.object(forKey: key) != nil else { return nil }
            return defaults.integer(forKey: key)
        }
        set {
            if let newValue {
                defaults.set(newValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }
}

/// In-memory store for tests.
public final class InMemorySkippedVersionStore: SkippedVersionStore {
    public var skippedVersionCode: Int?

    public init(skippedVersionCode: Int? = nil) {
        self.skippedVersionCode = skippedVersionCode
    }
}
