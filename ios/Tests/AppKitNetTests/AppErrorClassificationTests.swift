import Foundation
import XCTest

@testable import AppKitNet

/// One assertion per classification the network layer is allowed to make, plus the rule that
/// governs all of them: **cancellation is never a classification.** A caller branches on
/// `error.kind` to decide what to show, so every entry in this table is a UI decision, not a
/// cosmetic detail.
final class AppErrorClassificationTests: XCTestCase {
    // MARK: - Timeout

    func testTimeoutStaysTimeout() {
        let error = AppError.classify(URLError(.timedOut))
        XCTAssertEqual(error.kind, .timeout)
        XCTAssertNil(error.code)
        XCTAssertNotNil(error.underlying)
    }

    // MARK: - Connectivity

    func testEveryConnectivityFailureIsNoConnectivity() {
        let codes: [URLError.Code] = [
            .notConnectedToInternet,
            .networkConnectionLost,
            .cannotFindHost,
            .cannotConnectToHost,
            .dnsLookupFailed,
            .dataNotAllowed,
            .internationalRoamingOff,
        ]
        for code in codes {
            // "No network" is the one error whose remedy is the user's ("check your connection"),
            // so it must not be lumped into `.unknown`.
            XCTAssertEqual(AppError.classify(URLError(code)).kind, .noConnectivity, "\(code)")
        }
    }

    // MARK: - TLS

    func testEveryCertificateFailureIsSSL() {
        let codes: [URLError.Code] = [
            .secureConnectionFailed,
            .serverCertificateUntrusted,
            .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot,
            .serverCertificateNotYetValid,
            .clientCertificateRejected,
            .clientCertificateRequired,
            .appTransportSecurityRequiresSecureConnection,
        ]
        for code in codes {
            // A TLS failure is never retryable and never the user's fault; collapsing it into
            // `.unknown` is how "the app is broken" gets reported for a pinning mismatch.
            XCTAssertEqual(AppError.classify(URLError(code)).kind, .ssl, "\(code)")
        }
    }

    // MARK: - HTTP status

    func testHTTPStatusIsCarriedWithItsCodeAndOnlyServerErrorsAreRetryable() {
        let notFound = AppError.classify(AppError.http(code: 404, body: "nope"))
        XCTAssertEqual(notFound.kind, .http)
        XCTAssertEqual(notFound.code, 404)
        XCTAssertEqual(notFound.body, "nope")
        XCTAssertFalse(notFound.isRetryableStatus)

        for status in [400, 401, 409, 429, 499] {
            XCTAssertFalse(AppError.http(code: status).isRetryableStatus, "status \(status)")
        }
        for status in [500, 502, 503, 599] {
            XCTAssertTrue(AppError.http(code: status).isRetryableStatus, "status \(status)")
        }
        // No status at all (a transport failure turned into an `AppError`) is not "retryable".
        XCTAssertFalse(AppError.unknown(URLError(.badServerResponse)).isRetryableStatus)
    }

    func testAStatusSurvivesClassificationUntouched() {
        let original = AppError.http(code: 503, body: "later")
        let classified = AppError.classify(original)
        // Re-wrapping would lose the code and body every call site reads.
        XCTAssertEqual(classified.code, 503)
        XCTAssertEqual(classified.body, "later")
    }

    // MARK: - Decoding

    func testDecodingFailureIsSerialization() {
        struct Payload: Decodable { let id: Int }
        do {
            _ = try JSONDecoder().decode(Payload.self, from: Data("not json".utf8))
            XCTFail("expected a DecodingError")
        } catch {
            XCTAssertEqual(AppError.classify(error).kind, .serialization)
        }
    }

    func testUnrecognisedErrorsBecomeUnknownWithoutLosingTheCause() {
        struct Weird: Error {}
        let error = AppError.classify(Weird())
        XCTAssertEqual(error.kind, .unknown)
        XCTAssertNotNil(error.underlying)

        // A response URLSession could not even interpret as HTTP.
        XCTAssertEqual(AppError.classify(URLError(.badServerResponse)).kind, .unknown)
    }

    // MARK: - Cancellation

    func testCancellationInEitherShapeIsRecognised() {
        // Both shapes are real: Swift's own error, and the one `URLSession` actually produces when
        // a task is cancelled mid-flight. A predicate that only knows the first one is how a
        // dismissed screen keeps rendering a network error.
        XCTAssertTrue(AppError.isCancellation(CancellationError()))
        XCTAssertTrue(AppError.isCancellation(URLError(.cancelled)))

        XCTAssertFalse(AppError.isCancellation(URLError(.timedOut)))
        XCTAssertFalse(AppError.isCancellation(URLError(.notConnectedToInternet)))
        XCTAssertFalse(AppError.isCancellation(AppError.http(code: 500)))
    }

    func testClassificationOfACancellationIsUnknownIfItEverReachesHere() {
        // `classify` is not the cancellation gate — `isCancellation` is, and both SDK entry points
        // consult it first. If a host calls `classify` directly with a cancellation, the honest
        // answer is `.unknown` with the cause kept, not a fabricated transport kind.
        let error = AppError.classify(URLError(.cancelled))
        XCTAssertEqual(error.kind, .unknown)
        XCTAssertEqual((error.underlying as? URLError)?.code, .cancelled)
    }

    // MARK: - Presentation

    func testEveryKindHasAPresentableDescription() {
        XCTAssertEqual(AppError.http(code: 503).errorDescription, "HTTP 503")
        XCTAssertEqual(AppError(kind: .http).errorDescription, "HTTP -1")
        XCTAssertEqual(AppError.timeout(URLError(.timedOut)).errorDescription, "The request timed out.")
        XCTAssertEqual(AppError.noConnectivity(URLError(.notConnectedToInternet)).errorDescription, "No network connectivity.")
        XCTAssertEqual(AppError.ssl(URLError(.secureConnectionFailed)).errorDescription, "Secure connection failed.")
        XCTAssertEqual(AppError.serialization(URLError(.badServerResponse)).errorDescription, "The response could not be read.")
    }

    func testLongErrorBodiesAreTruncated() {
        let long = String(repeating: "x", count: AppError.bodyTruncationLimit * 3)
        let body = AppError.http(code: 500, body: long).body
        XCTAssertEqual(body?.count, AppError.bodyTruncationLimit + 1)
        XCTAssertTrue(body?.hasSuffix("…") ?? false)
    }

    // MARK: - safeApiCall

    func testSafeApiCallClassifiesFailuresInsteadOfThrowingThem() async throws {
        let timeout = try await safeApiCall { throw URLError(.timedOut) }
        XCTAssertEqual((timeout.error as? AppError)?.kind, .timeout)

        // An `AppError` that already carries a status keeps it: the caller needs the code.
        let http = try await safeApiCall { throw AppError.http(code: 409, body: "conflict") }
        XCTAssertEqual((http.error as? AppError)?.kind, .http)
        XCTAssertEqual((http.error as? AppError)?.code, 409)
    }

    func testSafeApiCallRethrowsCancellationInBothShapes() async {
        let shapes: [any Error] = [CancellationError(), URLError(.cancelled)]
        for shape in shapes {
            do {
                _ = try await safeApiCall { throw shape }
                XCTFail("\(shape) must not become a result value")
            } catch is CancellationError {
                // expected — and for the `URLError` shape this is the normalisation that keeps the
                // `.failure` path unreachable.
            } catch {
                XCTFail("expected CancellationError for \(shape), got \(error)")
            }
        }
    }

    func testSafeApiCallSucceedsWithoutTouchingTheValue() async throws {
        let result = try await safeApiCall { "payload" }
        XCTAssertEqual(result.value, "payload")
        XCTAssertNil(result.error)
    }
}
