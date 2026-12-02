import Foundation
import XCTest

@testable import AppKitNet

// MARK: - Test doubles

/// Answers from a handler and records what was actually sent — same shape as the stub in
/// `AppKitAuthNetBridgeTests`, deliberately duplicated: test targets are separate modules and the
/// seam's own invariant must be provable without pulling the auth bridge into `AppKitNet`.
final class InterceptorStubURLProtocol: URLProtocol {
    struct Recorded: Equatable {
        let authorization: String?
        let trace: String?
    }

    private static let lock = NSLock()
    // Same justification as `TransportTestSupport`: both fields are only ever read or written
    // inside `lock.lock()`/`unlock()` (in `reset` and `recorded`), so `nonisolated(unsafe)` is a
    // statement about the lock, not a way around the checker.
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
        Self.lock.lock()
        Self.storage.append(
            Recorded(
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                trace: request.value(forHTTPHeaderField: "X-Trace")
            )
        )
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
}

/// Records how often each hook ran, so "at most once" can be asserted rather than assumed.
final class RecordingRequestInterceptor: HTTPRequestInterceptor {
    private let lock = NSLock()
    private var decorateCount = 0
    private var retryCount = 0
    var replacementToken: String?
    var decorateError: (any Error)?
    var retryError: (any Error)?

    func decorate(_ request: HttpRequest) async throws -> HttpRequest {
        bumpDecorateCount()
        if let decorateError { throw decorateError }
        var decorated = request
        decorated.headers["X-Trace"] = "trace-1"
        return decorated
    }

    func authorizeRetry(for request: HttpRequest, response: HttpResponse) async throws -> HttpRequest? {
        bumpRetryCount()
        if let retryError { throw retryError }
        guard let replacementToken else { return nil }
        var replaced = request
        replaced.headers["Authorization"] = "Bearer \(replacementToken)"
        return replaced
    }

    var decorateCalls: Int {
        readDecorateCount()
    }

    var retryCalls: Int {
        readRetryCount()
    }

    // Locking lives in synchronous helpers: `NSLock.lock()` is `noasync` (an error in Swift 6
    // language mode), and the counters are read from the test thread while hooks run elsewhere.
    private func bumpDecorateCount() {
        lock.lock()
        decorateCount += 1
        lock.unlock()
    }

    private func bumpRetryCount() {
        lock.lock()
        retryCount += 1
        lock.unlock()
    }

    private func readDecorateCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return decorateCount
    }

    private func readRetryCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return retryCount
    }
}

// MARK: - Tests

final class HTTPRequestInterceptorTests: XCTestCase {
    private let url = URL(string: "https://api.example.com/v1/thing")!

    override func setUp() {
        super.setUp()
        InterceptorStubURLProtocol.reset { _ in 200 }
    }

    func testDecoratedRequestIsWhatGetsSent() async throws {
        InterceptorStubURLProtocol.reset { _ in 200 }
        let interceptor = RecordingRequestInterceptor()
        let client = makeClient(interceptor: interceptor)

        _ = try await client.send(HttpRequest(url: url))

        XCTAssertEqual(InterceptorStubURLProtocol.recorded.first?.trace, "trace-1")
        XCTAssertEqual(interceptor.decorateCalls, 1)
        XCTAssertEqual(interceptor.retryCalls, 0)
    }

    func testUnauthorizedResponseIsReplayedExactlyOnce() async throws {
        // The server rejects the replacement token too: the second 401 must be the final answer.
        InterceptorStubURLProtocol.reset { _ in 401 }
        let interceptor = RecordingRequestInterceptor()
        interceptor.replacementToken = "fresh"
        let client = makeClient(interceptor: interceptor)

        let response = try await client.sendAcceptingHTTPErrors(HttpRequest(url: url))

        XCTAssertEqual(response.status, 401)
        XCTAssertEqual(InterceptorStubURLProtocol.recorded.count, 2)
        XCTAssertEqual(InterceptorStubURLProtocol.recorded.last?.authorization, "Bearer fresh")
        XCTAssertEqual(interceptor.retryCalls, 1, "the 401 hook must not run again for the replay")
    }

    func testInterceptorErrorsAreNotClassifiedIntoAppError() async {
        InterceptorStubURLProtocol.reset { _ in 401 }
        let interceptor = RecordingRequestInterceptor()
        interceptor.retryError = SampleAuthError()
        let client = makeClient(interceptor: interceptor)

        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("expected the domain error to propagate")
        } catch is SampleAuthError {
            // A credential failure is not a transport failure; wrapping it in `AppError.unknown`
            // would make "your session expired" indistinguishable from "the network broke".
        } catch {
            XCTFail("expected SampleAuthError, got \(error)")
        }
    }

    func testDecorateFailurePropagatesUnwrapped() async {
        InterceptorStubURLProtocol.reset { _ in 200 }
        let interceptor = RecordingRequestInterceptor()
        interceptor.decorateError = SampleAuthError()
        let client = makeClient(interceptor: interceptor)

        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("expected the domain error to propagate")
        } catch is SampleAuthError {
            // expected
        } catch {
            XCTFail("expected SampleAuthError, got \(error)")
        }
        XCTAssertTrue(InterceptorStubURLProtocol.recorded.isEmpty)
    }

    func testWithoutAnInterceptorNothingIsRetriedOn401() async throws {
        InterceptorStubURLProtocol.reset { _ in 401 }
        let client = URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: .disabled,
            sleeper: { _ in }
        )

        let response = try await client.sendAcceptingHTTPErrors(HttpRequest(url: url))

        XCTAssertEqual(response.status, 401)
        // The seam is opt-in: a host that never wires auth must see exactly one request.
        XCTAssertEqual(InterceptorStubURLProtocol.recorded.count, 1)
    }

    func testRetryPolicyBudgetIsIndependentOfTheAuthorizedReplay() async throws {
        // 401 → replay, then the replay answers 503, and the ordinary retry budget still applies.
        // The two budgets must not share a counter: a credential refresh is not a transient-error
        // retry.
        var statuses = [401, 503, 200]
        InterceptorStubURLProtocol.reset { _ in
            statuses.isEmpty ? 200 : statuses.removeFirst()
        }
        let interceptor = RecordingRequestInterceptor()
        interceptor.replacementToken = "fresh"
        let client = makeClient(interceptor: interceptor)

        let response = try await client.send(HttpRequest(url: url))

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(InterceptorStubURLProtocol.recorded.count, 3)
    }

    func testFactoryHandsTheInterceptorToEveryClientItVends() async throws {
        InterceptorStubURLProtocol.reset { _ in 200 }
        let interceptor = RecordingRequestInterceptor()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InterceptorStubURLProtocol.self]
        let factory = HttpClientFactory(
            retryPolicy: RetryPolicy(),
            requestInterceptor: interceptor,
            baseConfiguration: configuration
        )

        _ = try await factory.httpClient().send(HttpRequest(url: url))
        _ = try await factory.longLivedHttpClient().send(HttpRequest(url: url))

        // Both clients are decorated: a download of a private file needs the same header as any
        // other call, and a client that silently skipped decoration would 401 in production only.
        XCTAssertEqual(interceptor.decorateCalls, 2)
        XCTAssertEqual(InterceptorStubURLProtocol.recorded.compactMap(\.trace), ["trace-1", "trace-1"])
    }

    private func makeClient(interceptor: RecordingRequestInterceptor) -> URLSessionHttpClient {
        URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: RetryPolicy(),
            requestInterceptor: interceptor,
            sleeper: { _ in }
        )
    }

    private func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InterceptorStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private struct SampleAuthError: Error {}
}
