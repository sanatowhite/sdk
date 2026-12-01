import Foundation

/// The one way AppKit talks HTTP.
public protocol HttpClient: AnyObject {
    /// Sends the request and returns the response.
    ///
    /// - Throws: `AppError` — including `.http` for a non-2xx status after retries are
    ///   exhausted. That mirrors Retrofit's contract on Android (a non-2xx **throws**
    ///   `HttpException`), which is what `safeApiCall` was written against; call sites that
    ///   need to inspect an error response use `sendAcceptingHTTPErrors`.
    func send(_ request: HttpRequest) async throws -> HttpResponse

    /// Same as `send`, but returns 4xx/5xx responses instead of throwing `.http`.
    /// For flows that legitimately branch on a status (a 409 conflict, a 404 probe).
    func sendAcceptingHTTPErrors(_ request: HttpRequest) async throws -> HttpResponse
}

public final class URLSessionHttpClient: HttpClient {
    private let session: URLSession
    private let retryInterceptor: RetryInterceptor
    private let metricsSink: NetworkMetricsSink?
    private let requestInterceptor: (any HTTPRequestInterceptor)?
    private let sleeper: @Sendable (Double) async -> Void

    /// - Parameters:
    ///   - metricsSink: where per-request timings go (see `NetworkMetricsSink`).
    ///   - requestInterceptor: optional credential/tracing seam. `nil` is the default and
    ///     keeps the client exactly as it behaved before this parameter existed — the whole
    ///     reason the seam is a defaulted parameter accepting an `AppKitNet`-owned protocol
    ///     rather than a dependency on `AppKitAuth`.
    ///   - sleeper: injectable so a test can observe backoff without waiting.
    ///     Production default really sleeps.
    public init(
        session: URLSession = .shared,
        retryPolicy: RetryPolicy = RetryPolicy(),
        metricsSink: NetworkMetricsSink? = nil,
        requestInterceptor: (any HTTPRequestInterceptor)? = nil,
        sleeper: @escaping @Sendable (Double) async -> Void = URLSessionHttpClient.realSleep
    ) {
        self.session = session
        self.retryInterceptor = RetryInterceptor(policy: retryPolicy)
        self.metricsSink = metricsSink
        self.requestInterceptor = requestInterceptor
        self.sleeper = sleeper
    }

    public static let realSleep: @Sendable (Double) async -> Void = { seconds in
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    public func send(_ request: HttpRequest) async throws -> HttpResponse {
        let response = try await sendAcceptingHTTPErrors(request)
        guard response.isSuccessful else {
            throw AppError.http(code: response.status, body: response.bodyString)
        }
        return response
    }

    public func sendAcceptingHTTPErrors(_ request: HttpRequest) async throws -> HttpResponse {
        var attempt = 0
        // Decorated exactly once, outside the retry loop: re-decorating a retried request would
        // re-read a token that the 401 path just replaced. Interceptor errors are deliberately
        // *not* classified into `AppError` — a token failure is not a transport failure.
        var current = try await decorate(request)
        var usedAuthorizedRetry = false

        while true {
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let response: HttpResponse
            do {
                response = try await perform(current)
            } catch {
                // Cancellation is never retried and never wrapped — swallowing a cancel is
                // how a "dismissed" screen keeps a request running.
                if error is CancellationError { throw error }
                report(request: current, status: nil, startedAt: startedAt, failed: true)
                throw AppError.classify(error)
            }
            report(request: current, status: response.status, startedAt: startedAt, failed: !response.isSuccessful)

            // 401 self-heal: at most one replacement attempt per call. The budget is separate
            // from `RetryPolicy.maxRetries` on purpose — a credential refresh is not a
            // transient-error retry, and it must not eat the idempotency budget of a POST.
            if response.status == 401, !usedAuthorizedRetry,
               let retried = try await authorizeRetry(for: current, response: response) {
                usedAuthorizedRetry = true
                current = retried
                continue
            }

            let decision = retryInterceptor.decide(
                method: current.method,
                attempt: attempt,
                status: response.status,
                retryAfterHeader: response.header("Retry-After")
            )
            guard case let .retry(afterSeconds) = decision else { return response }
            attempt += 1
            await sleeper(afterSeconds)
        }
    }

    private func decorate(_ request: HttpRequest) async throws -> HttpRequest {
        guard let requestInterceptor else { return request }
        return try await requestInterceptor.decorate(request)
    }

    private func authorizeRetry(
        for request: HttpRequest,
        response: HttpResponse
    ) async throws -> HttpRequest? {
        guard let requestInterceptor else { return nil }
        return try await requestInterceptor.authorizeRetry(for: request, response: response)
    }

    private func perform(_ request: HttpRequest) async throws -> HttpResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if let timeout = request.timeout {
            urlRequest.timeoutInterval = timeout
        }

        let (data, response) = try await session.data(for: urlRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AppError.unknown(URLError(.badServerResponse))
        }
        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                headers[key] = value
            }
        }
        return HttpResponse(status: httpResponse.statusCode, headers: headers, body: data)
    }

    private func report(
        request: HttpRequest,
        status: Int?,
        startedAt: UInt64,
        failed: Bool
    ) {
        guard let metricsSink else { return }
        let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
        metricsSink.onRequestCompleted(
            NetworkRequestMetrics(
                routeTemplate: request.routeLabel,
                method: request.method.rawValue,
                httpStatus: status,
                totalMillis: Int64(elapsed / 1_000_000),
                failed: failed
            )
        )
    }
}
