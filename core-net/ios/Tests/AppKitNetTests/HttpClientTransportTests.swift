import Foundation
import XCTest

@testable import AppKitNet

/// The retry policy as it behaves **on the wire**: how many requests actually go out, what the
/// client waits between them, and which `AppError` a caller finally sees.
///
/// `RetryInterceptorTests` covers the decision function; this file covers the client that obeys it,
/// because "the decision was `.retry`" and "a second request really left" are different claims and
/// only the second one is what a user experiences.
final class HttpClientTransportTests: XCTestCase {
    private let url = URL(string: "https://api.example.com/v1/things/7")!

    override func setUp() {
        super.setUp()
        ScriptedURLProtocol.reset([.status(200)])
    }

    // MARK: - Happy path

    func testSuccessfulResponseIsDecodedAndDecorateStepIsSkipped() async throws {
        struct Payload: Decodable, Equatable { let id: Int }
        ScriptedURLProtocol.reset([.status(200, body: #"{"id":42}"#)])

        let client = makeClient()
        let payload = try await client.request(HttpRequest(url: url), as: Payload.self)

        XCTAssertEqual(payload, Payload(id: 42))
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 1)
        XCTAssertEqual(ScriptedURLProtocol.invocations[0].method, "GET")
        XCTAssertEqual(ScriptedURLProtocol.invocations[0].url, url)
    }

    func testHeadersAndBodyReachTheTransport() async throws {
        struct Body: Encodable { let name: String }
        ScriptedURLProtocol.reset([.status(201)])

        var request = try HttpRequest.json(url, method: .post, body: Body(name: "plaud"))
        request.headers["X-Trace"] = "trace-1"
        _ = try await makeClient().send(request)

        let sent = ScriptedURLProtocol.invocations[0]
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.headers["X-Trace"], "trace-1")
        XCTAssertEqual(sent.headers["Content-Type"], "application/json")
        XCTAssertEqual(String(data: sent.body, encoding: .utf8), #"{"name":"plaud"}"#)
    }

    func testPerRequestTimeoutOverridesTheSessionDefault() async throws {
        ScriptedURLProtocol.reset([.status(200)])

        _ = try await makeClient().send(HttpRequest(url: url, timeout: 3))
        _ = try await makeClient().send(HttpRequest(url: url))

        // The per-request value wins. Leaving it nil must *not* set anything on the `URLRequest`
        // (a `0` there would mean "fail immediately"), so the second request keeps Foundation's
        // own default and the session-level timeouts stay in charge (asserted in
        // `HttpClientFactoryTests`).
        XCTAssertEqual(ScriptedURLProtocol.invocations[0].timeoutInterval, 3)
        XCTAssertEqual(ScriptedURLProtocol.invocations[1].timeoutInterval, 60)
    }

    // MARK: - Retry

    func testServerErrorIsRetriedAndTheSuccessIsReturned() async throws {
        ScriptedURLProtocol.reset([.status(503), .status(503), .status(200, body: "ok")])
        let delays = DelayRecorder()

        let response = try await makeClient(delays: delays).send(HttpRequest(url: url))

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.bodyString, "ok")
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 3)
        // `Retry-After` was absent, so the local exponential backoff applies: 0.5, then 1.0.
        XCTAssertEqual(delays.delays, [0.5, 1.0])
    }

    func testExhaustedRetriesThrowAnHTTPAppErrorCarryingStatusAndBody() async {
        ScriptedURLProtocol.reset([.status(503, body: "maintenance")])
        let client = URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: RetryPolicy(maxRetries: 2),
            sleeper: { _ in }
        )

        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("a non-2xx answer must throw, like Retrofit's HttpException on Android")
        } catch let error as AppError {
            // The classification a caller branches on after the retries are gone: not `.timeout`,
            // not `.unknown` — `.http` with the status the server kept sending.
            XCTAssertEqual(error.kind, .http)
            XCTAssertEqual(error.code, 503)
            XCTAssertEqual(error.body, "maintenance")
            XCTAssertTrue(error.isRetryableStatus)
        } catch {
            XCTFail("expected AppError, got \(error)")
        }
        // maxRetries 2 ⇒ the first send plus two replays.
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 3)
    }

    func testOnlyIdempotentMethodsAreReplayed() async {
        // Android's `RetryInterceptor.IDEMPOTENT_METHODS` — the matrix must not drift per platform.
        let expectedReplays: [HTTPMethod: Int] = [
            .get: 2, .head: 2, .options: 2, .put: 2, .delete: 2,
            .post: 1, .patch: 1,
        ]

        for (method, expected) in expectedReplays {
            ScriptedURLProtocol.reset([.status(503), .status(200)])
            _ = try? await makeClient().sendAcceptingHTTPErrors(HttpRequest(url: url, method: method))
            XCTAssertEqual(
                ScriptedURLProtocol.invocations.count,
                expected,
                "\(method.rawValue) sent \(ScriptedURLProtocol.invocations.map(\.method))"
            )
        }
    }

    func testClientErrorsAreNotReplayed() async throws {
        ScriptedURLProtocol.reset([.status(404, body: "gone"), .status(200)])

        let response = try await makeClient().sendAcceptingHTTPErrors(HttpRequest(url: url))

        XCTAssertEqual(response.status, 404)
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 1)
    }

    func testTransportFailuresAreClassifiedAndNeverReplayed() async {
        ScriptedURLProtocol.reset([.failure(.timedOut), .status(200)])

        do {
            _ = try await makeClient().send(HttpRequest(url: url))
            XCTFail("expected a timeout to surface")
        } catch let error as AppError {
            XCTAssertEqual(error.kind, .timeout)
        } catch {
            XCTFail("expected AppError, got \(error)")
        }
        // A transport error has no status to judge, so the retry policy has nothing to say about
        // it; whatever retry the host wants belongs to a layer that knows the semantics of the
        // call. Pinned because "silently retry everything" is an easy, tempting change.
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 1)
    }

    func testDecodeFailureSurfacesAsSerializationError() async {
        ScriptedURLProtocol.reset([.status(200, body: "not json")])
        struct Payload: Decodable { let id: Int }

        do {
            _ = try await makeClient().request(HttpRequest(url: url), as: Payload.self)
            XCTFail("expected a serialization failure")
        } catch let error as AppError {
            XCTAssertEqual(error.kind, .serialization)
        } catch {
            XCTFail("expected AppError, got \(error)")
        }
    }

    // MARK: - Retry-After

    func testRateLimitHonoursRetryAfterSecondsInsteadOfTheLocalBackoff() async throws {
        ScriptedURLProtocol.reset([
            .status(429, headers: ["Retry-After": "7"]),
            .status(200),
        ])
        let delays = DelayRecorder()

        let response = try await makeClient(delays: delays).send(HttpRequest(url: url))

        XCTAssertEqual(response.status, 200)
        // What the server asked for, not the 0.5 s the local policy would have picked.
        XCTAssertEqual(delays.delays, [7])
    }

    func testRetryAfterInHTTPDateFormFallsBackToTheLocalBackoff() async throws {
        // `Retry-After` has two legal forms. Only the integer-seconds form is honoured, on both
        // platforms (Android's interceptor calls `toLongOrNull` on the header), so a server that
        // sends a date gets the local backoff instead of a wildly long wait. Pinned as an
        // intentional cross-platform parity choice, not as an oversight.
        ScriptedURLProtocol.reset([
            .status(429, headers: ["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"]),
            .status(200),
        ])
        let delays = DelayRecorder()

        _ = try await makeClient(delays: delays).send(HttpRequest(url: url))

        XCTAssertEqual(delays.delays, [0.5])
    }

    func testRetryAfterIsIgnoredOnAServerError() async throws {
        // Android reads `Retry-After` only for 429. A 503 that happens to carry the header must
        // still use the local backoff, otherwise the two platforms disagree about the same server.
        ScriptedURLProtocol.reset([
            .status(503, headers: ["Retry-After": "7"]),
            .status(200),
        ])
        let delays = DelayRecorder()

        _ = try await makeClient(delays: delays).send(HttpRequest(url: url))

        XCTAssertEqual(delays.delays, [0.5])
    }

    func testBackoffIsCappedAtTheConfiguredCeiling() async throws {
        ScriptedURLProtocol.reset([.status(503)])
        let delays = DelayRecorder()
        let client = URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: RetryPolicy(maxRetries: 3, baseDelaySeconds: 1, maxDelaySeconds: 2),
            sleeper: { delays.append($0) }
        )

        _ = try await client.sendAcceptingHTTPErrors(HttpRequest(url: url))

        // 1, 2, then the ceiling keeps it at 2 instead of 4.
        XCTAssertEqual(delays.delays, [1, 2, 2])
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 4)
    }

    func testDisabledPolicySendsExactlyOnce() async throws {
        let delays = DelayRecorder()
        let client = URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: .disabled,
            sleeper: { delays.append($0) }
        )

        let response = try await client.sendAcceptingHTTPErrors(HttpRequest(url: url))

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 1)
        XCTAssertTrue(delays.delays.isEmpty)
    }

    // MARK: - send vs sendAcceptingHTTPErrors

    func testSendAcceptingHTTPErrorsReturnsTheFinalErrorResponseInsteadOfThrowing() async throws {
        ScriptedURLProtocol.reset([.status(409, body: "conflict")])
        let client = makeClient()

        let response = try await client.sendAcceptingHTTPErrors(HttpRequest(url: url))
        XCTAssertEqual(response.status, 409)
        XCTAssertFalse(response.isSuccessful)

        // The same answer through `send` is the throwing contract (Retrofit's `HttpException` on
        // Android), which is what `safeApiCall` call sites are written against.
        do {
            _ = try await client.send(HttpRequest(url: url))
            XCTFail("send must throw on a non-2xx status")
        } catch let error as AppError {
            XCTAssertEqual(error.kind, .http)
            XCTAssertEqual(error.code, 409)
            XCTAssertEqual(error.body, "conflict")
        } catch {
            XCTFail("expected AppError, got \(error)")
        }
    }

    // MARK: - Metrics

    func testEveryAttemptIsReportedWithItsOwnStatus() async {
        ScriptedURLProtocol.reset([.status(503), .status(200)])
        let sink = RecordingNetworkMetricsSink()

        _ = try? await URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: RetryPolicy(),
            metricsSink: sink,
            sleeper: { _ in }
        ).send(HttpRequest(url: url, routeTemplate: "GET /v1/things/{id}"))

        XCTAssertEqual(sink.recorded.map(\.httpStatus), [503, 200])
        XCTAssertEqual(sink.recorded.map(\.failed), [true, false])
        // The template, never the concrete path: per-endpoint cardinality must stay bounded.
        XCTAssertEqual(
            Set(sink.recorded.map(\.routeTemplate)),
            ["GET /v1/things/{id}"]
        )
        XCTAssertEqual(sink.recorded.map(\.method), ["GET", "GET"])
        XCTAssertTrue(sink.recorded.allSatisfy { $0.totalMillis >= 0 })
    }

    func testTransportFailureIsReportedWithANilStatus() async {
        ScriptedURLProtocol.reset([.failure(.notConnectedToInternet)])
        let sink = RecordingNetworkMetricsSink()

        _ = try? await URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: RetryPolicy(),
            metricsSink: sink,
            sleeper: { _ in }
        ).send(HttpRequest(url: url))

        XCTAssertEqual(sink.recorded.count, 1)
        // nil, not 0/-1: a transport failure has no status, and a fake one pollutes dashboards.
        XCTAssertNil(sink.recorded[0].httpStatus)
        XCTAssertTrue(sink.recorded[0].failed)
        // No `routeTemplate` ⇒ "METHOD path", still not a full URL with a query.
        XCTAssertEqual(sink.recorded[0].routeTemplate, "GET /v1/things/7")
    }

    func testWithoutASinkNothingIsReportedAndTheCallStillWorks() async throws {
        let response = try await makeClient().send(HttpRequest(url: url))
        XCTAssertEqual(response.status, 200)
    }

    // MARK: - The interceptor seam from the transport's side

    func testWithoutAnInterceptorNothingIsAddedToTheRequest() async throws {
        _ = try await makeClient().send(HttpRequest(url: url, headers: ["X-Caller": "1"]))

        let sent = ScriptedURLProtocol.invocations[0]
        // `nil` interceptor ⇒ zero decoration is the documented original behaviour: a host that
        // never wires auth must not suddenly send a header nobody set.
        XCTAssertEqual(sent.headers["X-Caller"], "1")
        XCTAssertNil(sent.headers["Authorization"])
    }

    func testDecorateRunsOnceAcrossRetries() async throws {
        ScriptedURLProtocol.reset([.status(503), .status(503), .status(200)])
        let interceptor = RecordingRequestInterceptor()
        let client = URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: RetryPolicy(),
            requestInterceptor: interceptor,
            sleeper: { _ in }
        )

        _ = try await client.send(HttpRequest(url: url))

        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 3)
        // Re-decorating a retried request would re-read a credential the 401 path may just have
        // replaced, and would make the header depend on how many retries happened.
        XCTAssertEqual(interceptor.decorateCalls, 1)
        XCTAssertEqual(interceptor.retryCalls, 0, "authorizeRetry belongs to 401, not to a retry")
        XCTAssertEqual(
            Set(ScriptedURLProtocol.invocations.compactMap { $0.headers["X-Trace"] }),
            ["trace-1"]
        )
    }

    // MARK: - Cancellation

    func testTaskCancellationSurfacesAsCancellationNotAsAnAppError() async {
        ScriptedURLProtocol.reset([.hang])
        let client = makeClient()

        // `url` is a computed property on the test case; reading it *inside* the Task would
        // capture `self` (not Sendable) and ask the runtime to send it across isolation. Bind it
        // first so the closure captures only Sendables.
        let request = HttpRequest(url: url)
        let task = Task { try await client.send(request) }
        await ScriptedURLProtocol.firstArrival.wait()
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("a cancelled request must not succeed")
        } catch is CancellationError {
            // The invariant from `safeApiCall`'s doc comment: cancellation stays cancellation all
            // the way out, because that is the only thing that stops a dismissed screen from
            // rendering "network error".
        } catch {
            XCTFail("cancellation must not be classified into an AppError, got \(error)")
        }
        // And it was not retried: a cancel is the one "error" that must never earn a replay.
        XCTAssertEqual(ScriptedURLProtocol.invocations.count, 1)
    }

    // MARK: - Helpers

    private func makeClient(delays: DelayRecorder = DelayRecorder()) -> URLSessionHttpClient {
        URLSessionHttpClient(
            session: stubSession(),
            retryPolicy: RetryPolicy(),
            sleeper: { delays.append($0) }
        )
    }
}
