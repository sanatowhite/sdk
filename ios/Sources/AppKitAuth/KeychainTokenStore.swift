import Foundation

#if canImport(Security)
import Security

/// The raw keychain primitive, injectable so `KeychainTokenStore`'s logic is testable on a
/// machine where the real keychain would prompt or be unavailable (CI, a bare CLI test
/// process). The production implementation is `SecurityKeychainBackend` right below.
public protocol KeychainBackend: AnyObject {
    func set(_ data: Data, service: String, account: String) -> Int32
    func get(service: String, account: String) -> (status: Int32, data: Data?)
    func delete(service: String, account: String) -> Int32
}

/// `SecItem*`-backed backend.
///
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` rather than the default: a token
/// must still be readable after a background relaunch, and must not be carried to another
/// device by an encrypted backup restore.
///
/// ⚠️ The class is **not** marked as a framework-wide dependency: `AppKitAuth`'s public
/// signatures expose only `TokenStore`, never a `Security` type (ADR 0011 condition 2 applied
/// to this module).
public final class SecurityKeychainBackend: KeychainBackend {
    private let accessGroup: String?

    public init(accessGroup: String? = nil) {
        self.accessGroup = accessGroup
    }

    public func set(_ data: Data, service: String, account: String) -> Int32 {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return errSecSuccess }
        guard updateStatus == errSecItemNotFound else { return updateStatus }

        query.merge(attributes) { _, new in new }
        return SecItemAdd(query as CFDictionary, nil)
    }

    public func get(service: String, account: String) -> (status: Int32, data: Data?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item as? Data)
    }

    public func delete(service: String, account: String) -> Int32 {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecItemNotFound ? errSecSuccess : status
    }
}

/// Keychain-backed `TokenStore`.
///
/// The iOS counterpart of Android's "store the token, not the user snapshot" decision: the
/// keychain holds the token pair; everything else about the session is re-derived from the
/// backend on launch (`AuthState.unknown` → `signedIn`/`signedOut`).
public final class KeychainTokenStore: TokenStore {
    public static let defaultService = "io.sanato.appkit.auth"

    private let backend: any KeychainBackend
    private let service: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(backend: any KeychainBackend = SecurityKeychainBackend(), service: String = KeychainTokenStore.defaultService) {
        self.backend = backend
        self.service = service
    }

    public func save(_ token: StoredAuthToken, forAccount account: String) throws {
        guard let data = try? encoder.encode(token) else { throw TokenStoreError.encodingFailed }
        let status = backend.set(data, service: service, account: account)
        guard status == errSecSuccess else { throw TokenStoreError.keychainFailed(status: status) }
    }

    public func load(forAccount account: String) throws -> StoredAuthToken? {
        let result = backend.get(service: service, account: account)
        if result.status == errSecItemNotFound { return nil }
        guard result.status == errSecSuccess, let data = result.data else {
            throw TokenStoreError.keychainFailed(status: result.status)
        }
        do {
            return try decoder.decode(StoredAuthToken.self, from: data)
        } catch {
            // An item that cannot be decoded is unusable and will never become usable: leaving it
            // in the keychain makes every cold launch fail the same way (a field rename or a
            // stored format from an older build is enough to produce one), and returning the bare
            // `DecodingError` would escape the error domain hosts switch on. Delete it and report
            // the failure in `TokenStoreError`'s terms — the caller's next `load` is clean.
            _ = backend.delete(service: service, account: account)
            throw TokenStoreError.keychainFailed(status: errSecDecode)
        }
    }

    public func delete(forAccount account: String) throws {
        let status = backend.delete(service: service, account: account)
        guard status == errSecSuccess else { throw TokenStoreError.keychainFailed(status: status) }
    }
}
#endif
