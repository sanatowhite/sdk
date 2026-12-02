import Foundation
import XCTest

@testable import AppKitNet

/// The factory is the single place where timeouts and the retry policy are decided. Its one
/// non-obvious rule (ADR 0012/0013) is **derive, don't mutate**: a call site that needs "no overall
/// timeout" gets its own client instead of changing the shared one underneath every other request.
final class HttpClientFactoryTests: XCTestCase {
    private let url = URL(string: "https://api.example.com/v1/things")!

    override func setUp() {
        super.setUp()
        ScriptedURLProtocol.reset([.status(200)])
    }

    // MARK: - Timeouts

    func testTheSharedSessionCarriesTheStandardTimeouts() {
        let factory = makeFactory()

        let configuration = factory.urlSession.configuration
        // OkHttp's contract on Android: `callTimeout` bounds the whole call, `readTimeout` the
        // idle gap. Getting these backwards is invisible until something hangs in production.
        XCTAssertEqual(configuration.timeoutIntervalForResource, HttpClientFactory.defaultRequestTimeout)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, HttpClientFactory.defaultReadTimeout)
        XCTAssertEqual(HttpClientFactory.defaultRequestTimeout, 30)
        XCTAssertEqual(HttpClientFactory.defaultReadTimeout, 15)
        // A request must fail rather than silently wait for connectivity forever; "offline" is
        // reported through `NetworkMonitor`, not by a request that never returns.
        XCTAssertFalse(configuration.waitsForConnectivity)
    }

    func testTheLongLivedSessionHasNoOverallTimeoutButKeepsTheIdleOne() {
        let factory = makeFactory()

        let configuration = factory.longLivedURLSession.configuration
        XCTAssertEqual(configuration.timeoutIntervalForResource, Double.greatestFiniteMagnitude)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, HttpClientFactory.defaultReadTimeout)
    }

    func testDerivedClientsDoNotShareTheSessionOrItsTimeout() {
        let factory = makeFactory()

        // Two sessions, not one mutated twice: downloading a file must not raise the timeout for
        // every other request in the app.
        XCTAssertFalse(factory.urlSession === factory.longLivedURLSession)
        XCTAssertNotEqual(
            factory.urlSession.configuration.timeoutIntervalForResource,
            factory.longLivedURLSession.configuration.timeoutIntervalForResource
        )
        // Lazy singletons: the same session, not a new one per access (a new `URLSession` per
        // request loses connection reuse and cookie state).
        XCTAssertTrue(factory.urlSession === factory.urlSession)
        XCTAssertTrue(factory.longLivedURLSession === factory.longLivedURLSession)
    }

    // MARK: - Retry policy per client

    func testTheOrdinaryClientRetriesAndTheLongLivedOneDoesNot() async throws {
        ScriptedURLProtocol.reset([.status(503), .status(200)])
        let factory = makeFactory()

        let ordinary = try await factory.httpClient().send(HttpRequest(url: url))
        XCTAssertEqual(ordinary.status, 200)
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 2, "the shared client retries")

        ScriptedURLProtocol.reset([.status(503), .status(200)])
        let longLived = try await factory.longLivedHttpClient().sendAcceptingHTTPErrors(HttpRequest(url: url))
        XCTAssertEqual(longLived.status, 503)
        // The download queue implements its own attempt/backoff; stacking a second policy here
        // multiplies the retries (ADR 0013).
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 1)
    }

    func testTheFactoryRetryPolicyIsWhatTheOrdinaryClientUses() async throws {
        ScriptedURLProtocol.reset([.status(503), .status(503), .status(503), .status(200)])
        let factory = HttpClientFactory(
            retryPolicy: RetryPolicy(maxRetries: 1, baseDelaySeconds: 0.25, maxDelaySeconds: 1),
            baseConfiguration: stubConfiguration()
        )

        _ = try await factory.httpClient().sendAcceptingHTTPErrors(HttpRequest(url: url))

        // maxRetries 1 ⇒ one replay, whatever the settings on any other client. The real sleeper
        // sleeps 0.25 s here on purpose: that is the production path, and it is short enough not
        // to matter for the suite.
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 2)
    }

    // MARK: - Metrics sink propagation

    func testTheSinkIsHandedToEveryClientTheFactoryVends() async throws {
        let sink = RecordingNetworkMetricsSink()
        let factory = HttpClientFactory(metricsSink: sink, baseConfiguration: stubConfiguration())

        _ = try await factory.httpClient().send(HttpRequest(url: url))
        _ = try await factory.longLivedHttpClient().send(HttpRequest(url: url))

        // A host wires one sink; both clients must feed it, or downloads disappear from timings.
        XCTAssertEqual(sink.recorded.count, 2)
        XCTAssertEqual(sink.recorded.map(\.httpStatus), [200, 200])
    }

    // MARK: - Helpers

    private func makeFactory() -> HttpClientFactory {
        HttpClientFactory(baseConfiguration: stubConfiguration())
    }

    /// Same transport as every other test here, but with the factory's own timeouts overwritten
    /// onto the copies it makes — hence the short `requestTimeout` is irrelevant for everything
    /// except a hung request.
    private func stubConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedURLProtocol.self]
        return configuration
    }
}
