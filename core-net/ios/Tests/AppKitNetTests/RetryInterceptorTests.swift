import XCTest
@testable import AppKitNet

final class RetryInterceptorTests: XCTestCase {
    private let interceptor = RetryInterceptor(
        policy: RetryPolicy(maxRetries: 2, baseDelaySeconds: 0.5, maxDelaySeconds: 8)
    )

    func testServerErrorIsRetriedWithExponentialBackoff() {
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 503),
            .retry(afterSeconds: 0.5)
        )
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 1, status: 503),
            .retry(afterSeconds: 1.0)
        )
    }

    func testRetriesStopAtMaxRetries() {
        XCTAssertEqual(interceptor.decide(method: .get, attempt: 2, status: 503), .stop)
    }

    func testNonIdempotentPostIsNeverRetried() {
        // Retrying a POST may duplicate a side effect the server already applied.
        XCTAssertEqual(interceptor.decide(method: .post, attempt: 0, status: 503), .stop)
        XCTAssertEqual(interceptor.decide(method: .patch, attempt: 0, status: 503), .stop)
    }

    func testRateLimitHonoursRetryAfter() {
        // 6s is inside this policy's 8s ceiling, so the header is taken verbatim. The
        // over-the-ceiling case lives in `RetryPolicyDecisionTests`.
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 429, retryAfterHeader: "6"),
            .retry(afterSeconds: 6)
        )
    }

    func testRateLimitFallsBackToBackoffWhenHeaderIsUnusable() {
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 429, retryAfterHeader: "soon"),
            .retry(afterSeconds: 0.5)
        )
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 429, retryAfterHeader: nil),
            .retry(afterSeconds: 0.5)
        )
    }

    func testClientErrorIsNotRetried() {
        XCTAssertEqual(interceptor.decide(method: .get, attempt: 0, status: 404), .stop)
        XCTAssertEqual(interceptor.decide(method: .get, attempt: 0, status: 200), .stop)
    }

    func testBackoffIsCapped() {
        let capped = RetryInterceptor(
            policy: RetryPolicy(maxRetries: 10, baseDelaySeconds: 1, maxDelaySeconds: 3)
        )
        XCTAssertEqual(capped.exponentialBackoff(attempt: 8), 3)
    }

    func testDisabledPolicyNeverRetries() {
        let disabled = RetryInterceptor(policy: .disabled)
        XCTAssertEqual(disabled.decide(method: .get, attempt: 0, status: 503), .stop)
    }
}

final class AppErrorTests: XCTestCase {
    func testClassifyMapsURLSessionCodes() {
        XCTAssertEqual(
            AppError.classify(URLError(.timedOut)).kind,
            .timeout
        )
        XCTAssertEqual(
            AppError.classify(URLError(.notConnectedToInternet)).kind,
            .noConnectivity
        )
        XCTAssertEqual(
            AppError.classify(URLError(.serverCertificateUntrusted)).kind,
            .ssl
        )
    }

    func testClassifyPassesThroughAlreadyClassifiedErrors() {
        let original = AppError.http(code: 418, body: "teapot")
        let classified = AppError.classify(original)
        XCTAssertEqual(classified.kind, .http)
        XCTAssertEqual(classified.code, 418)
    }

    func testHTTPBodyIsTruncated() {
        let long = String(repeating: "x", count: AppError.bodyTruncationLimit + 100)
        let error = AppError.http(code: 500, body: long)
        XCTAssertLessThanOrEqual(error.body?.count ?? 0, AppError.bodyTruncationLimit + 1)
    }
}

final class SafeApiCallTests: XCTestCase {
    private struct SampleError: Error {}

    func testSuccessWrapsValue() async throws {
        let result = try await safeApiCall { 42 }
        XCTAssertEqual(result.value, 42)
    }

    func testFailureIsClassifiedNotSwallowed() async throws {
        let result = try await safeApiCall { throw URLError(.timedOut) }
        XCTAssertEqual((result.error as? AppError)?.kind, .timeout)
    }

    func testCancellationIsRethrownNotReturned() async {
        do {
            _ = try await safeApiCall { throw CancellationError() }
            XCTFail("cancellation must not become a result value")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }
}

final class HttpResponseTests: XCTestCase {
    func testHeaderLookupIsCaseInsensitive() {
        let response = HttpResponse(status: 200, headers: ["Retry-After": "5"])
        XCTAssertEqual(response.header("retry-after"), "5")
    }

    func testDecodeFailureBecomesSerializationError() {
        let response = HttpResponse(status: 200, body: Data("not json".utf8))
        XCTAssertThrowsError(try response.decode([String].self)) { error in
            XCTAssertEqual((error as? AppError)?.kind, .serialization)
        }
    }
}
