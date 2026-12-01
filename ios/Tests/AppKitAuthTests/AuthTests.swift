import AppKitCommon
import XCTest
@testable import AppKitAuth

final class SessionScopedRegistryTests: XCTestCase {
    func testClearAllInvokesEveryRegisteredStore() async {
        let registry = SessionScopedRegistry()
        var cleared: [String] = []
        registry.register(ClosureSessionScopedStore { cleared.append("a") })
        registry.register(ClosureSessionScopedStore { cleared.append("b") })
        XCTAssertEqual(registry.count, 2)

        await registry.clearAll()
        XCTAssertEqual(Set(cleared), ["a", "b"])
    }

    func testEmptyRegistryIsSafe() async {
        let registry = SessionScopedRegistry()
        await registry.clearAll()
        XCTAssertEqual(registry.count, 0)
    }
}

final class AuthStateTests: XCTestCase {
    func testUnknownIsNotSignedOut() {
        // The whole reason `.unknown` exists: a start screen must not flash a login form while the
        // persisted session is still being restored.
        XCTAssertFalse(AuthState.unknown.isSignedOut)
        XCTAssertNil(AuthState.unknown.user)
    }

    func testSignedOutCarriesReason() {
        let state = AuthState.signedOut(reason: .sessionExpired)
        XCTAssertTrue(state.isSignedOut)
        XCTAssertEqual(state, .signedOut(reason: .sessionExpired))
    }

    func testSignedInExposesUser() {
        let user = AuthUser(uid: "u1", email: "a@b.c", providers: [.password])
        XCTAssertEqual(AuthState.signedIn(user).user, user)
        XCTAssertFalse(AuthState.signedIn(user).isSignedOut)
    }
}

final class AuthErrorTests: XCTestCase {
    func testInvalidCredentialsCopyStaysNeutral() {
        // With enumeration protection, "wrong password" and "no such account" are indistinguishable
        // — copy that leaks which one it was must never ship.
        let message = AuthError(kind: .invalidCredentials).localizedDescription
        XCTAssertEqual(message, "Email or password is incorrect.")
        XCTAssertFalse(message.lowercased().contains("no account"))
    }

    func testConflictCarriesLinkingHandle() {
        let error = AuthError(
            kind: .accountExistsWithDifferentCredential,
            email: "a@b.c",
            conflictID: "google.com"
        )
        XCTAssertEqual(error.conflictID, "google.com")
    }
}

final class TokenStoreTests: XCTestCase {
    func testInMemoryStoreRoundTrip() throws {
        let store = InMemoryTokenStore()
        let token = StoredAuthToken(accessToken: "a", refreshToken: "r", expiresAt: Date(timeIntervalSince1970: 100))
        try store.save(token, forAccount: "uid")
        XCTAssertEqual(try store.load(forAccount: "uid"), token)

        try store.delete(forAccount: "uid")
        XCTAssertNil(try store.load(forAccount: "uid"))
    }

    func testKeychainStoreRoundTripAgainstAFakeBackend() throws {
        // A fake backend, not the real keychain: a CLI test process may have no keychain access and
        // must never prompt. The logic under test (encode → store → decode) is what matters.
        let backend = FakeKeychainBackend()
        let store = KeychainTokenStore(backend: backend, service: "svc")
        let token = StoredAuthToken(accessToken: "token-1")

        try store.save(token, forAccount: "uid")
        XCTAssertEqual(try store.load(forAccount: "uid"), token)
        XCTAssertEqual(backend.setCalls, 1)

        try store.delete(forAccount: "uid")
        XCTAssertNil(try store.load(forAccount: "uid"))
    }

    func testExpiredTokenIsReported() {
        let expired = StoredAuthToken(accessToken: "a", expiresAt: Date(timeIntervalSinceNow: -1))
        XCTAssertTrue(expired.isExpired)
        let live = StoredAuthToken(accessToken: "a", expiresAt: Date(timeIntervalSinceNow: 60))
        XCTAssertFalse(live.isExpired)
        XCTAssertFalse(StoredAuthToken(accessToken: "a").isExpired)
    }
}

private final class FakeKeychainBackend: KeychainBackend {
    private var storage: [String: Data] = [:]
    private(set) var setCalls = 0

    func set(_ data: Data, service: String, account: String) -> Int32 {
        setCalls += 1
        storage["\(service)|\(account)"] = data
        return 0
    }

    func get(service: String, account: String) -> (status: Int32, data: Data?) {
        guard let data = storage["\(service)|\(account)"] else {
            return (-25300, nil) // errSecItemNotFound
        }
        return (0, data)
    }

    func delete(service: String, account: String) -> Int32 {
        storage.removeValue(forKey: "\(service)|\(account)")
        return 0
    }
}
