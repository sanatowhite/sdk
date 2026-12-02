import AppKitAuth
import AppKitNet
import Foundation
import XCTest

@testable import AppKitAuthNetBridge

// MARK: - Test doubles

/// A `URLProtocol` stub: answers from a handler and records what was actually sent.
///
/// The bridge's whole job is "what ended up on the wire on the second attempt", so the assertion
/// has to be made against a real `URLSession` request, not against a mock of `URLSessionHttpClient`.
/// `URLProtocol` is the only injection point `URLSession` offers, and it exercises the real
/// decorate → 401 → replay path.
final class StubURLProtocol: URLProtocol {
    struct Recorded: Equatable {
        let url: URL
        let method: String
        let authorization: String?
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: ((URLRequest) -> (status: Int, body: Data))?
    private nonisolated(unsafe) static var storage: [Recorded] = []

    static func reset(handler: @escaping (URLRequest) -> (status: Int, body: Data)) {
        lock.lock()
        self.handler = handler
        self.storage = []
        lock.unlock()
    }

    static var recorded: [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    private static func record(_ request: URLRequest) {
        lock.lock()
        storage.append(
            Recorded(
                url: request.url ?? URL(string: "about:blank")!,
                method: request.httpMethod ?? "GET",
                authorization: request.value(forHTTPHeaderField: "Authorization")
            )
        )
        lock.unlock()
    }

    private static func respond(_ request: URLRequest) -> (status: Int, body: Data) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        return handler?(request) ?? (status: 500, body: Data())
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.record(request)
        let (status, body) = Self.respond(request)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "about:blank")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Implements just enough of `AuthTokenProvider` to drive the authorizer.
///
/// `@unchecked Sendable` because `AuthTokenProvider` now requires it (Swift 6): the authorizer
/// hands the provider to an `actor` that coalesces concurrent refreshes. `refreshCountStorage` is
/// guarded by `lock`; the four knobs below (`current`/`refreshed`/`*Error`/`refreshDelay`) are
/// written by the test *before* the concurrent section starts and only read afterwards, which is
/// the same contract the real provider has.
final class FakeAuthTokenProvider: AuthTokenProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var refreshCountStorage = 0

    var current: String
    var refreshed: String
    var currentError: (any Error)?
    var refreshError: (any Error)?
    /// Widens the window in which a concurrent caller can join the in-flight refresh.
    var refreshDelay: TimeInterval = 0

    init(current: String = "stale-token", refreshed: String = "fresh-token") {
        self.current = current
        self.refreshed = refreshed
    }

    func currentToken() async throws -> String {
        if let currentError { throw currentError }
        return current
    }

    func refreshToken() async throws -> String {
        // Counted before sleeping: the concurrency test asserts on "how many refreshes were
        // started", and a counter incremented after the sleep would under-report a storm.
        bumpRefreshCount()

        if refreshDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(refreshDelay * 1_000_000_000))
        }
        if let refreshError { throw refreshError }
        return refreshed
    }

    var refreshCount: Int {
        readRefreshCount()
    }

    // Locking lives in synchronous helpers: `NSLock.lock()` is `noasync` (an error in Swift 6
    // language mode), and these counters are touched from concurrent tasks.
    private func bumpRefreshCount() {
        lock.lock()
        refreshCountStorage += 1
        lock.unlock()
    }

    private func readRefreshCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return refreshCountStorage
    }
}

// MARK: - Tests

final class AuthRequestAuthorizerTests: XCTestCase {
    private let url = URL(string: "https://api.example.com/v1/me")!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset { _ in (status: 500, body: Data()) }
    }

    func testUnauthorizedResponseRefreshesOnceAndReplaysWithTheFreshToken() async throws {
        StubURLProtocol.reset { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" {
                return (status: 200, body: Data("{}".utf8))
            }
            return (status: 401, body: Data())
        }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider)

        let response = try await client.send(HttpRequest(url: url))

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(provider.refreshCount, 1)
        let sent = StubURLProtocol.recorded
        XCTAssertEqual(sent.count, 2, "a 401 must be replayed exactly once")
        XCTAssertEqual(sent.first?.authorization, "Bearer stale-token")
        XCTAssertEqual(sent.last?.authorization, "Bearer fresh-token")
    }

    func testRefreshFailureSurfacesAsAuthErrorAndIsNotReplayed() async {
        StubURLProtocol.reset { _ in (status: 401, body: Data()) }
        let provider = FakeAuthTokenProvider()
        provider.refreshError = AuthError(kind: .requiresRecentLogin)
        let client = makeClient(provider: provider)

        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("a dead refresh token must surface, not be swallowed into a generic 401")
        } catch let error as AuthError {
            XCTAssertEqual(error.kind, .requiresRecentLogin)
        } catch {
            XCTFail("expected AuthError, got \(error)")
        }
        XCTAssertEqual(provider.refreshCount, 1)
        XCTAssertEqual(StubURLProtocol.recorded.count, 1, "no replay when the refresh failed")
    }

    func testNonAuthRefreshFailureIsNormalisedIntoAnAuthError() async {
        StubURLProtocol.reset { _ in (status: 401, body: Data()) }
        let provider = FakeAuthTokenProvider()
        provider.refreshError = URLError(.notConnectedToInternet)
        let client = makeClient(provider: provider)

        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("expected a normalised AuthError")
        } catch let error as AuthError {
            // The UI needs "check your connection" to stay distinguishable from "sign in again".
            XCTAssertEqual(error.kind, .network)
        } catch {
            XCTFail("expected AuthError, got \(error)")
        }
    }

    func testConcurrentUnauthorizedResponsesShareOneRefresh() async throws {
        StubURLProtocol.reset { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" {
                return (status: 200, body: Data())
            }
            return (status: 401, body: Data())
        }
        let provider = FakeAuthTokenProvider()
        provider.refreshDelay = 0.2
        let client = makeClient(provider: provider)

        // Bind the request outside the group: `group.addTask` takes a `sending` closure, and
        // reading `self.url` inside it would capture the (non-Sendable) test case.
        let request = HttpRequest(url: url)
        let statuses = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<10 {
                group.addTask { try await client.send(request).status }
            }
            var collected: [Int] = []
            for try await status in group { collected.append(status) }
            return collected
        }

        XCTAssertEqual(statuses.count, 10)
        XCTAssertTrue(statuses.allSatisfy { $0 == 200 })
        // Ten 401s, one refresh: with rotating refresh tokens N parallel refreshes would
        // invalidate each other and sign the user out.
        XCTAssertEqual(provider.refreshCount, 1)
    }

    func testRefreshReturningTheSameTokenDoesNotReplay() async {
        StubURLProtocol.reset { _ in (status: 401, body: Data()) }
        let provider = FakeAuthTokenProvider(current: "same-token", refreshed: "same-token")
        let client = makeClient(provider: provider)

        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("a 401 that never heals must not be replayed forever")
        } catch let error as AppError {
            XCTAssertEqual(error.kind, .http)
            XCTAssertEqual(error.code, 401)
        } catch {
            XCTFail("expected AppError.http, got \(error)")
        }
        XCTAssertEqual(StubURLProtocol.recorded.count, 1)
    }

    func testCallerSuppliedAuthorizationHeaderIsNotOverwritten() async throws {
        StubURLProtocol.reset { _ in (status: 200, body: Data()) }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider)

        _ = try await client.send(
            HttpRequest(url: url, headers: ["Authorization": "Bearer service-token"])
        )

        XCTAssertEqual(StubURLProtocol.recorded.first?.authorization, "Bearer service-token")
        XCTAssertEqual(provider.refreshCount, 0)
    }

    func testSignedOutRequestIsSentUnauthenticatedInsteadOfFailingLocally() async throws {
        StubURLProtocol.reset { _ in (status: 200, body: Data()) }
        let provider = FakeAuthTokenProvider()
        provider.currentError = AuthError(kind: .notSignedIn)
        let client = makeClient(provider: provider)

        let response = try await client.send(HttpRequest(url: url))

        // A public endpoint must still work while signed out; a protected one answers 401,
        // which is the honest answer.
        XCTAssertEqual(response.status, 200)
        XCTAssertNil(StubURLProtocol.recorded.first?.authorization)
    }

    // MARK: - Host allow-list

    func testTokenIsAttachedToAHostOnTheAllowList() async throws {
        StubURLProtocol.reset { _ in (status: 200, body: Data()) }
        let provider = FakeAuthTokenProvider()
        // Upper-cased on purpose: a hand-written allow-list need not match URL.host's casing, and
        // "the host is listed but spelled differently" must not silently stop authentication.
        let client = makeClient(provider: provider, allowedHosts: ["API.EXAMPLE.COM"])

        _ = try await client.send(HttpRequest(url: url))

        XCTAssertEqual(StubURLProtocol.recorded.first?.authorization, "Bearer stale-token")
    }

    func testTokenIsNotAttachedToAHostOutsideTheAllowList() async throws {
        StubURLProtocol.reset { _ in (status: 200, body: Data()) }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider, allowedHosts: ["api.example.com"])

        _ = try await client.send(HttpRequest(url: URL(string: "https://evil.example.com/v1/me")!))

        // Nothing else stops this: the authorizer handed the user's bearer token to whatever host a
        // request pointed at — a redirect target, a URL out of remote config.
        XCTAssertNil(StubURLProtocol.recorded.first?.authorization)
    }

    func testUnauthorizedResponseFromAHostOutsideTheAllowListIsNotRetried() async throws {
        StubURLProtocol.reset { _ in (status: 401, body: Data()) }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider, allowedHosts: ["api.example.com"])

        do {
            _ = try await client.send(HttpRequest(url: URL(string: "https://evil.example.com/v1/me")!))
            XCTFail("the 401 must surface")
        } catch let error as AppError {
            XCTAssertEqual(error.code, 401)
        }

        // A replay here would answer any host's 401 with a freshly minted login token; the decorate
        // side's allow-list does not cover this path.
        XCTAssertEqual(provider.refreshCount, 0)
        XCTAssertEqual(StubURLProtocol.recorded.count, 1)
    }

    func testNilAllowListKeepsTheHistoricalBehaviourOfAttachingToAnyHost() async throws {
        StubURLProtocol.reset { _ in (status: 200, body: Data()) }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider, allowedHosts: nil)

        _ = try await client.send(HttpRequest(url: URL(string: "https://anything.example.com/v1/me")!))

        // The default must not change what an existing consumer's client does — it is a documented
        // footgun, not a behaviour change.
        XCTAssertEqual(StubURLProtocol.recorded.first?.authorization, "Bearer stale-token")
    }

    // MARK: - "The caller's own header wins" applies to the retry too

    func testCallerSuppliedTokenIsNotOverwrittenOnRetry() async throws {
        StubURLProtocol.reset { _ in (status: 401, body: Data()) }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider)

        do {
            _ = try await client.send(
                HttpRequest(url: url, headers: [AuthHeader.name: "Bearer service-token"])
            )
            XCTFail("the caller's own token was rejected; its 401 is the answer")
        } catch let error as AppError {
            XCTAssertEqual(error.code, 401)
        }

        // `decorate` deliberately leaves a caller-set header alone ("a caller that set one means
        // it"). `authorizeRetry` used to contradict that by replaying the request with the *user's*
        // token — swapping a service credential for a session credential mid-request.
        XCTAssertEqual(provider.refreshCount, 0)
        XCTAssertEqual(StubURLProtocol.recorded.count, 1)
    }

    private func makeClient(
        provider: FakeAuthTokenProvider,
        allowedHosts: Set<String>? = nil
    ) -> URLSessionHttpClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSessionHttpClient(
            session: URLSession(configuration: configuration),
            metricsSink: nil,
            requestInterceptor: AuthRequestAuthorizer(tokenProvider: provider, allowedHosts: allowedHosts),
            sleeper: { _ in }
        )
    }
}

final class AuthHeaderTests: XCTestCase {
    func testBearerFramingRoundTrips() {
        XCTAssertEqual(AuthHeader.value(forToken: "abc"), "Bearer abc")
        XCTAssertEqual(AuthHeader.token(fromValue: "Bearer abc"), "abc")
    }

    func testForeignOrMissingSchemeIsNotMistakenForAToken() {
        XCTAssertNil(AuthHeader.token(fromValue: "Basic abc"))
        XCTAssertNil(AuthHeader.token(fromValue: nil))
    }
}

final class AuthWebSocketTokenProviderTests: XCTestCase {
    func testHandshakeUsesTheCurrentTokenWithoutForcingARefresh() async throws {
        let provider = FakeAuthTokenProvider(current: "cached-token")
        let adapter = AuthWebSocketTokenProvider(tokenProvider: provider)

        let token = try await adapter.token()

        XCTAssertEqual(token, "cached-token")
        // Forcing a refresh per reconnect turns a flaky network into a token-endpoint storm.
        XCTAssertEqual(provider.refreshCount, 0)
    }
}
