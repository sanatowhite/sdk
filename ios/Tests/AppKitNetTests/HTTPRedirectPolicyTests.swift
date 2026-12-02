import Foundation
import XCTest

@testable import AppKitNet

/// `URLSession`'s default is "follow any `3xx`, whatever origin it names". That is a
/// credential-and-provenance problem, not a cosmetic one: the hop happens *after* the caller's
/// headers were attached, and `HttpResponse` does not carry the URL the bytes actually came
/// from. These tests pin the optional stricter policy and, just as importantly, pin the
/// **default**: `.followAny` must keep behaving exactly as before, because a host that depends
/// on a cross-origin hop (pre-signed URL → CDN) would otherwise start failing on upgrade.
final class HTTPRedirectPolicyTests: XCTestCase {
    private let origin = URL(string: "https://api.example.com/v1/things")!

    // MARK: - The rule

    func testSameHostAndSchemeIsSameOrigin() {
        XCTAssertTrue(RedirectOrigin.isSameOrigin(origin, URL(string: "https://api.example.com/elsewhere")!))
    }

    func testADifferentHostIsNotSameOrigin() {
        XCTAssertFalse(RedirectOrigin.isSameOrigin(origin, URL(string: "https://cdn.example.com/elsewhere")!))
    }

    func testADifferentSchemeIsNotSameOrigin() {
        // https -> http is a silent downgrade, so it must not count as "the same place".
        XCTAssertFalse(RedirectOrigin.isSameOrigin(origin, URL(string: "http://api.example.com/elsewhere")!))
    }

    func testAPortChangeIsStillSameOrigin() {
        // Same host, same credentials audience; ports are not part of the decision (the iOS
        // download transport's guard makes the same call — see `DownloadRedirectPolicy`).
        XCTAssertTrue(RedirectOrigin.isSameOrigin(origin, URL(string: "https://api.example.com:8443/x")!))
    }

    func testHostComparisonIsCaseInsensitive() {
        XCTAssertTrue(RedirectOrigin.isSameOrigin(origin, URL(string: "https://API.Example.COM/x")!))
    }

    // MARK: - The guard's answer, in the shape `URLSession` asks for it

    func testGuardFollowsASameOriginHop() {
        let guardObject = SameOriginRedirectGuard(initialURL: origin)
        XCTAssertNotNil(decision(of: guardObject, to: URL(string: "https://api.example.com/moved")!))
    }

    func testGuardRefusesAnOffOriginHop() {
        let guardObject = SameOriginRedirectGuard(initialURL: origin)
        XCTAssertNil(
            decision(of: guardObject, to: URL(string: "https://evil.example.com/collect")!),
            "refusing (nil) is what stops the request — with its Authorization header — from being re-sent"
        )
    }

    // MARK: - The default is unchanged

    func testFactoryDefaultsToFollowingAnyRedirect() async throws {
        ScriptedURLProtocol.reset([.status(200)])
        let factory = HttpClientFactory(baseConfiguration: stubConfiguration())

        XCTAssertEqual(factory.redirectPolicy, .followAny)
        let response = try await factory.httpClient().send(HttpRequest(url: origin))
        XCTAssertEqual(response.status, 200)
    }

    func testFactoryVendsTheConfiguredPolicy() {
        let factory = HttpClientFactory(redirectPolicy: .sameOrigin, baseConfiguration: stubConfiguration())
        XCTAssertEqual(factory.redirectPolicy, .sameOrigin)
    }

    // The end-to-end half (a real `3xx` over a real socket, with the guard actually consulted on
    // the way) lives in `LocalHTTPRoundTripTests`: a `URLProtocol` stub cannot deliver a redirect
    // the way `URLSession` handles one, and faking it crashed the test bundle.

    // MARK: - Helpers

    /// Invokes the delegate the way `URLSession` does and returns the request it allowed
    /// (`nil` = do not follow).
    private func decision(of guardObject: SameOriginRedirectGuard, to target: URL) -> URLRequest? {
        var newRequest = URLRequest(url: target)
        newRequest.httpMethod = "GET"
        var allowed: URLRequest?
        let response = HTTPURLResponse(
            url: origin,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": target.absoluteString]
        )!
        guardObject.urlSession(
            URLSession.shared,
            task: URLSession.shared.dataTask(with: origin),
            willPerformHTTPRedirection: response,
            newRequest: newRequest
        ) { allowed = $0 }
        return allowed
    }

    private func stubConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedURLProtocol.self]
        return configuration
    }
}
