import Foundation
import XCTest

@testable import AppKitNet

/// The retry **decision** as a pure function: no socket, no sleep, no clock.
///
/// Mirrors Android `:core-net`'s `RetryInterceptor`. The promise this file guards is "both
/// platforms make the same decision for the same response" — every case here has a Kotlin
/// counterpart in `RetryInterceptor.kt`, and a change on one side that does not land on the other
/// breaks a test rather than a user's duplicate order.
final class RetryPolicyDecisionTests: XCTestCase {
    private let interceptor = RetryInterceptor(
        policy: RetryPolicy(maxRetries: 3, baseDelaySeconds: 0.5, maxDelaySeconds: 8)
    )

    // MARK: - Which methods

    func testIdempotentMethodsAreRetriedAndTheRestAreNot() {
        // `POST`/`PATCH` are excluded because replaying a request the server may have already
        // partially applied can create a duplicate side effect. Everything else is safe to repeat.
        let expected: [HTTPMethod: Bool] = [
            .get: true,
            .head: true,
            .options: true,
            .put: true,
            .delete: true,
            .post: false,
            .patch: false,
        ]

        for (method, retried) in expected {
            XCTAssertEqual(
                interceptor.decide(method: method, attempt: 0, status: 503),
                retried ? .retry(afterSeconds: 0.5) : .stop,
                "\(method.rawValue) on 503"
            )
            XCTAssertEqual(
                interceptor.decide(method: method, attempt: 0, status: 429),
                retried ? .retry(afterSeconds: 0.5) : .stop,
                "\(method.rawValue) on 429"
            )
        }
    }

    func testTheIdempotentSetMatchesAndroidExactly() {
        // Android: `setOf("GET", "HEAD", "OPTIONS", "PUT", "DELETE")`.
        XCTAssertEqual(
            RetryPolicy().idempotentMethods,
            [.get, .head, .options, .put, .delete]
        )
    }

    // MARK: - Which statuses

    func testOnlyServerErrorsAndRateLimitsAreRetried() {
        for status in [500, 501, 503, 599] {
            XCTAssertEqual(interceptor.decide(method: .get, attempt: 0, status: status), .retry(afterSeconds: 0.5))
        }
        XCTAssertEqual(interceptor.decide(method: .get, attempt: 0, status: 429), .retry(afterSeconds: 0.5))

        // A 3xx/4xx is the server telling us something actionable; retrying it only hides it.
        for status in [200, 204, 301, 304, 400, 401, 403, 404, 409, 422, 499, 600] {
            XCTAssertEqual(interceptor.decide(method: .get, attempt: 0, status: status), .stop, "status \(status)")
        }
    }

    // MARK: - Budget

    func testTheBudgetIsExactAndStopsAfterMaxRetries() {
        let policy = RetryInterceptor(policy: RetryPolicy(maxRetries: 2))
        // `attempt` counts retries already performed, so attempts 0 and 1 may retry and the third
        // answer is final.
        XCTAssertEqual(policy.decide(method: .get, attempt: 0, status: 500), .retry(afterSeconds: 0.5))
        XCTAssertEqual(policy.decide(method: .get, attempt: 1, status: 500), .retry(afterSeconds: 1.0))
        XCTAssertEqual(policy.decide(method: .get, attempt: 2, status: 500), .stop)
        XCTAssertEqual(policy.decide(method: .get, attempt: 99, status: 500), .stop)
    }

    func testDisabledPolicyNeverRetriesWhateverTheStatus() {
        let disabled = RetryInterceptor(policy: .disabled)
        XCTAssertEqual(RetryPolicy.disabled.maxRetries, 0)
        for status in [429, 500, 503] {
            XCTAssertEqual(disabled.decide(method: .get, attempt: 0, status: status), .stop)
        }
    }

    func testNegativeRetryBudgetNeverRetries() {
        // Nothing in the SDK creates one, but a host could; a negative cap must not be read as
        // "unlimited".
        let odd = RetryInterceptor(policy: RetryPolicy(maxRetries: -1))
        XCTAssertEqual(odd.decide(method: .get, attempt: 0, status: 503), .stop)
    }

    // MARK: - Backoff

    func testBackoffDoublesFromBaseAndStopsAtTheCeiling() {
        XCTAssertEqual(interceptor.exponentialBackoff(attempt: 0), 0.5)
        XCTAssertEqual(interceptor.exponentialBackoff(attempt: 1), 1)
        XCTAssertEqual(interceptor.exponentialBackoff(attempt: 2), 2)
        XCTAssertEqual(interceptor.exponentialBackoff(attempt: 3), 4)
        XCTAssertEqual(interceptor.exponentialBackoff(attempt: 4), 8)
        // Clamped, not wrapped: the ceiling holds no matter how many attempts went by.
        XCTAssertEqual(interceptor.exponentialBackoff(attempt: 40), 8)
    }

    func testBackoffIsDeterministicWithNoJitter() {
        // Deliberate cross-platform parity: Android's HTTP `RetryInterceptor` has no jitter (only
        // the WebSocket policy does), so two identical failures from one client get the identical
        // delay. If jitter is ever added here it must be added on both platforms and injected
        // through a `randomValue:` seam like the WebSocket policy uses.
        for attempt in 0..<6 {
            XCTAssertEqual(
                interceptor.exponentialBackoff(attempt: attempt),
                interceptor.exponentialBackoff(attempt: attempt)
            )
        }
    }

    func testNegativeAttemptIsTreatedAsTheFirstRetry() {
        // `pow(2, -3)` would give 0.0625 s; a caller passing a negative attempt should get the
        // base delay instead of an accidentally microscopic one.
        XCTAssertEqual(interceptor.exponentialBackoff(attempt: -3), 0.5)
        XCTAssertEqual(interceptor.decide(method: .get, attempt: -3, status: 503), .retry(afterSeconds: 0.5))
    }

    // MARK: - Retry-After

    func testIntegerSecondsFormIsParsed() {
        XCTAssertEqual(RetryInterceptor.retryAfterSeconds("0"), 0)
        XCTAssertEqual(RetryInterceptor.retryAfterSeconds("7"), 7)
        XCTAssertEqual(RetryInterceptor.retryAfterSeconds("120"), 120)
        // Servers pad headers; a leading/trailing space is not a reason to ignore the instruction.
        XCTAssertEqual(RetryInterceptor.retryAfterSeconds(" 7 "), 7)
        // `+7` is a legal delta-seconds value and both Swift's `Int(_:)` and Kotlin's
        // `toLongOrNull` accept it.
        XCTAssertEqual(RetryInterceptor.retryAfterSeconds("+7"), 7)
    }

    func testEveryUnusableFormFallsBackToTheLocalBackoff() {
        // HTTP-date is the *other* legal form. Neither platform parses it (Android calls
        // `toLongOrNull`), so it falls through to the backoff rather than being guessed at.
        XCTAssertNil(RetryInterceptor.retryAfterSeconds("Wed, 21 Oct 2015 07:28:00 GMT"))
        // Fractional values are rejected on purpose: honouring them here would make iOS wait
        // 12.5 s where Android waits the local 0.5 s for the exact same response.
        XCTAssertNil(RetryInterceptor.retryAfterSeconds("12.5"))
        XCTAssertNil(RetryInterceptor.retryAfterSeconds("1e3"))
        // A negative delay is not a delay.
        XCTAssertNil(RetryInterceptor.retryAfterSeconds("-1"))
        XCTAssertNil(RetryInterceptor.retryAfterSeconds("soon"))
        XCTAssertNil(RetryInterceptor.retryAfterSeconds(""))
        XCTAssertNil(RetryInterceptor.retryAfterSeconds("   "))
        XCTAssertNil(RetryInterceptor.retryAfterSeconds(nil))
    }

    func testRetryAfterWinsUpToTheSameCeilingAsTheLocalBackoff() {
        // The server's instruction wins over our own arithmetic, but not past the ceiling: the
        // header is attacker-controlled, and `maxDelaySeconds` (8 by default) is the one bound
        // both retry paths share — the same rule Android's interceptor applies.
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 429, retryAfterHeader: "7"),
            .retry(afterSeconds: 7)
        )
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 429, retryAfterHeader: "30"),
            .retry(afterSeconds: 8)
        )
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 2, status: 429, retryAfterHeader: "30"),
            .retry(afterSeconds: 8)
        )
        // An absurd value is clamped, not converted into a trapping `UInt64`.
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 429, retryAfterHeader: "99999999999999"),
            .retry(afterSeconds: 8)
        )
    }

    func testRetryAfterIsReadOnlyForRateLimits() {
        // Android reads the header only on 429. A 503 that happens to carry it must not stall the
        // client for whatever the server felt like.
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 0, status: 503, retryAfterHeader: "30"),
            .retry(afterSeconds: 0.5)
        )
    }

    func testRetryAfterDoesNotBypassTheRetryBudget() {
        XCTAssertEqual(
            interceptor.decide(method: .get, attempt: 3, status: 429, retryAfterHeader: "1"),
            .stop
        )
        XCTAssertEqual(
            interceptor.decide(method: .post, attempt: 0, status: 429, retryAfterHeader: "1"),
            .stop
        )
    }
}
