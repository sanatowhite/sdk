import AppKitAuth
import AppKitNet
import Foundation
import XCTest

@testable import AppKitAuthNetBridge

// MARK: - Stub

/// Records the whole request (not just the `Authorization` header) because the question this file
/// asks is "did the *replayed* request still carry the caller's body and headers" — a bridge that
/// healed a 401 by rebuilding the request from scratch would pass an authorization-only assertion
/// and break every POST in production.
final class WiringStubURLProtocol: URLProtocol {
    struct Recorded {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private static let lock = NSLock()
    // Only touched inside `lock` (see `reset`/`recorded`), so this is a statement about the lock.
    private nonisolated(unsafe) static var handler: ((URLRequest) -> Int)?
    private nonisolated(unsafe) static var storage: [Recorded] = []

    static func reset(handler: @escaping (URLRequest) -> Int) {
        lock.lock()
        self.handler = handler
        storage = []
        lock.unlock()
    }

    static var recorded: [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let recorded = Recorded(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.body(of: request)
        )
        Self.lock.lock()
        Self.storage.append(recorded)
        let handler = Self.handler
        Self.lock.unlock()

        let status = handler?(request) ?? 500
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "about:blank")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// A body handed to a `URLProtocol` arrives as a stream, not as `httpBody`.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

// MARK: - Tests

/// The authorizer as `URLSessionHttpClient` actually drives it.
///
/// `AuthRequestAuthorizerTests` proves the bridge in isolation; these prove the two halves agree
/// about the seam — that the replay is a *real* second request carrying the caller's payload, that a
/// 5xx is never mistaken for a credential problem, and that the single-flight slot is released so a
/// later 401 can heal again.
final class AuthInterceptorWiringTests: XCTestCase {
    private let url = URL(string: "https://api.example.com/v1/orders")!

    override func setUp() {
        super.setUp()
        WiringStubURLProtocol.reset { _ in 500 }
    }

    func testAnUnauthorizedPostIsReplayedOnceWithTokenBodyAndHeadersIntact() async throws {
        WiringStubURLProtocol.reset { request in
            request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" ? 201 : 401
        }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider)
        let body = Data(#"{"sku":"plaud","qty":2}"#.utf8)

        let response = try await client.send(
            HttpRequest(
                url: url,
                method: .post,
                headers: ["X-Idempotency-Key": "key-1", "Content-Type": "application/json"],
                body: body
            )
        )

        XCTAssertEqual(response.status, 201)
        XCTAssertEqual(provider.refreshCount, 1)
        let sent = WiringStubURLProtocol.recorded
        XCTAssertEqual(sent.count, 2)
        // A credential refresh is not a transport retry, so the POST is replayed — but only once,
        // and only with everything the caller sent.
        XCTAssertEqual(sent.map(\.method), ["POST", "POST"])
        XCTAssertEqual(sent[0].headers["Authorization"], "Bearer stale-token")
        XCTAssertEqual(sent[1].headers["Authorization"], "Bearer fresh-token")
        XCTAssertEqual(sent[1].body, body)
        XCTAssertEqual(sent[1].headers["X-Idempotency-Key"], "key-1")
        XCTAssertEqual(sent[1].headers["Content-Type"], "application/json")
    }

    func testAServerErrorIsNeverMistakenForAnExpiredCredential() async {
        WiringStubURLProtocol.reset { _ in 503 }
        let provider = FakeAuthTokenProvider()
        // Retry off, so the only second request that could appear is an auth replay.
        let client = makeClient(provider: provider, retryPolicy: .disabled)

        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("a 5xx must surface")
        } catch let error as AppError {
            XCTAssertEqual(error.kind, .http)
            XCTAssertEqual(error.code, 503)
        } catch {
            XCTFail("expected AppError, got \(error)")
        }

        // Refreshing on a 5xx would sign users out (or hammer the token endpoint) during an outage.
        XCTAssertEqual(provider.refreshCount, 0)
        XCTAssertEqual(WiringStubURLProtocol.recorded.count, 1)
    }

    func testALaterUnauthorizedRequestCanRefreshAgain() async {
        // The in-flight slot must be released when a refresh finishes; if it were not, the second
        // request's 401 would be answered from the *finished* task (or stall on it) and a genuinely
        // expired token would never be renewed again.
        WiringStubURLProtocol.reset { _ in 401 }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider, retryPolicy: .disabled)

        _ = try? await client.sendAcceptingHTTPErrors(HttpRequest(url: url))
        _ = try? await client.sendAcceptingHTTPErrors(HttpRequest(url: url))

        XCTAssertEqual(provider.refreshCount, 2)
    }

    func testACallerSuppliedLowercaseAuthorizationHeaderIsNotOverwritten() async throws {
        // HTTP header names are case-insensitive, so a caller using "authorization" must be treated
        // exactly like one using "Authorization" — otherwise the caller's service token silently
        // gets replaced by the user's.
        WiringStubURLProtocol.reset { _ in 200 }
        let provider = FakeAuthTokenProvider()
        let client = makeClient(provider: provider)

        _ = try await client.send(
            HttpRequest(url: url, headers: ["authorization": "Bearer service-token"])
        )

        // `URLSession` canonicalises header names on the way out (`authorization` arrives as
        // `Authorization`), so the assertion is on the *value*: the caller's token is still the one
        // being sent, and no refresh happened. That is the invariant — `headerValue`'s
        // case-insensitive lookup kept `decorate` from overwriting it.
        XCTAssertEqual(WiringStubURLProtocol.recorded.first?.headers["Authorization"], "Bearer service-token")
        XCTAssertEqual(provider.refreshCount, 0)
    }

    func testTheWebSocketHandshakeFailsLoudlyWhenThereIsNoToken() async {
        // Silently connecting without a token turns "you are signed out" into a mysterious 401 on
        // the upgrade, which a reconnect policy will happily retry forever.
        let provider = FakeAuthTokenProvider()
        provider.currentError = AuthError(kind: .notSignedIn)

        do {
            _ = try await AuthWebSocketTokenProvider(tokenProvider: provider).token()
            XCTFail("expected the auth error to surface")
        } catch let error as AuthError {
            XCTAssertEqual(error.kind, .notSignedIn)
        } catch {
            XCTFail("expected AuthError, got \(error)")
        }
    }

    private func makeClient(
        provider: FakeAuthTokenProvider,
        retryPolicy: RetryPolicy = RetryPolicy()
    ) -> URLSessionHttpClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WiringStubURLProtocol.self]
        return URLSessionHttpClient(
            session: URLSession(configuration: configuration),
            retryPolicy: retryPolicy,
            metricsSink: nil,
            requestInterceptor: AuthRequestAuthorizer(tokenProvider: provider),
            sleeper: { _ in }
        )
    }
}
