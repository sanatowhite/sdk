import Foundation

/// An access/refresh token pair as persisted between launches.
public struct StoredAuthToken: Equatable, Sendable, Codable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }
}

public enum TokenStoreError: Error, LocalizedError {
    case keychainFailed(status: Int32)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case let .keychainFailed(status): return "Keychain operation failed (status \(status))."
        case .encodingFailed: return "Token could not be encoded."
        }
    }
}

public protocol TokenStore: AnyObject {
    func save(_ token: StoredAuthToken, forAccount account: String) throws
    func load(forAccount account: String) throws -> StoredAuthToken?
    func delete(forAccount account: String) throws
}

/// In-memory token store. **Never** use this in a shipping host — it exists for tests,
/// previews, and for hosts that deliberately keep tokens in memory only.
public final class InMemoryTokenStore: TokenStore {
    private let lock = NSLock()
    private var storage: [String: StoredAuthToken] = [:]

    public init() {}

    public func save(_ token: StoredAuthToken, forAccount account: String) throws {
        lock.lock()
        storage[account] = token
        lock.unlock()
    }

    public func load(forAccount account: String) throws -> StoredAuthToken? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    public func delete(forAccount account: String) throws {
        lock.lock()
        storage.removeValue(forKey: account)
        lock.unlock()
    }
}
