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

/// What a `3xx` is allowed to do.
///
/// `URLSession`'s default is "follow anything", including a hop to a completely different
/// origin — and it does so **after** the caller's headers (an `Authorization`, a cookie) have
/// been attached, and `HttpResponse` does not report the URL the transfer ended on. A client
/// configured that way therefore cannot tell the caller "these bytes came from
/// `evil.example.com`", because urlSession silently replaced the request.
///
/// The two cases that exist:
///
/// - `.followAny`: the pre-existing behaviour, kept as the default so an existing consumer is
///   not silently tightened (a host that *depends* on a cross-origin hop — a pre-signed URL
///   redirecting to a CDN — would otherwise start failing). The risk is named on purpose: a
///   `3xx` from a compromised or hijacked origin moves the request, credentials included, to
///   whatever host `Location` names, and the response body is handed back as if it came from
///   the original URL.
/// - `.sameOrigin`: a hop that changes scheme or host is **not followed**; the `3xx` itself is
///   returned as the response, so `send` throws `AppError.http(code:)` with the redirect status
///   and `sendAcceptingHTTPErrors` hands back the `Location` header for the caller to inspect.
///   Nothing is ever sent to the new host, so no credential can leak to it.
///
/// What it deliberately is **not**: a redirect *manager*. There is no allowlist here (that is
/// `AppKitDownloadKit`'s `DownloadConfig.allowedRedirectHosts` on the Android side, and
/// `AppKitDownloadKit`'s own off-origin guard on this one) — a JSON API that legitimately moves
/// between two origins should be pointed at the right base URL instead.
public enum HTTPRedirectPolicy: Sendable, Equatable {
    /// Follow any `3xx`, whatever origin it names (the default; see this type's documentation).
    case followAny

    /// Refuse a hop that changes scheme or host — see this type's documentation.
    case sameOrigin
}

/// `Sendable` because a client is the thing you share between tasks — that is its whole job.
/// Every stored property is a `let`; `URLSession` is documented as safe to use from multiple
/// threads, `RetryInterceptor`/`HTTPRedirectPolicy` are value types, the sink and the request
/// interceptor are used for the duration of a single call, and `sleeper` is already `@Sendable`.
public final class URLSessionHttpClient: HttpClient, @unchecked Sendable {
    private let session: URLSession
    private let retryInterceptor: RetryInterceptor
    private let metricsSink: NetworkMetricsSink?
    private let requestInterceptor: (any HTTPRequestInterceptor)?
    private let redirectPolicy: HTTPRedirectPolicy
    private let sleeper: @Sendable (Double) async -> Void

    /// - Parameters:
    ///   - metricsSink: where per-request timings go (see `NetworkMetricsSink`).
    ///   - requestInterceptor: optional credential/tracing seam. `nil` is the default and
    ///     keeps the client exactly as it behaved before this parameter existed — the whole
    ///     reason the seam is a defaulted parameter accepting an `AppKitNet`-owned protocol
    ///     rather than a dependency on `AppKitAuth`.
    ///   - redirectPolicy: what a `3xx` may do. Defaults to `.followAny` for source/behaviour
    ///     compatibility; see `HTTPRedirectPolicy` for what that costs and why `.sameOrigin` is
    ///     the stricter option rather than the default.
    ///   - sleeper: injectable so a test can observe backoff without waiting.
    ///     Production default really sleeps.
    public init(
        session: URLSession = .shared,
        retryPolicy: RetryPolicy = RetryPolicy(),
        metricsSink: NetworkMetricsSink? = nil,
        requestInterceptor: (any HTTPRequestInterceptor)? = nil,
        redirectPolicy: HTTPRedirectPolicy = .followAny,
        sleeper: @escaping @Sendable (Double) async -> Void = URLSessionHttpClient.realSleep
    ) {
        self.session = session
        self.retryInterceptor = RetryInterceptor(policy: retryPolicy)
        self.metricsSink = metricsSink
        self.requestInterceptor = requestInterceptor
        self.redirectPolicy = redirectPolicy
        self.sleeper = sleeper
    }

    /// Ceiling for one `Task.sleep`. Both the server-provided `Retry-After` and a misconfigured
    /// `RetryPolicy` feed `realSleep`, and the header is attacker-controlled.
    public static let maxSingleSleepSeconds: Double = 300

    public static let realSleep: @Sendable (Double) async -> Void = { seconds in
        // Two failure modes are closed here, not in the interceptor, because "how long to wait"
        // is a policy question and "what a `TimeInterval` can be converted into" is a numeric one:
        //
        //   1. `UInt64(seconds * 1e9)` **traps** once the value exceeds ~1.8e10 seconds. A server
        //      answering `429` with `Retry-After: 99999999999999` used to kill the process on a
        //      background thread. Honouring the header does not require being convertible.
        //   2. Even without the trap, sleeping for days is indistinguishable from a hang, and
        //      `URLSession`'s resource timeout does not cover `Task.sleep`.
        //
        // So the header is honoured as "at least this long, up to the ceiling"; past the ceiling
        // the retry budget (`RetryPolicy.maxRetries`) is what ends the sequence.
        guard seconds.isFinite, seconds > 0 else { return }
        let clamped = min(seconds, maxSingleSleepSeconds)
        try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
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
                // how a "dismissed" screen keeps a request running. `URLSession` reports a
                // cancelled task as `URLError(.cancelled)`, so it is normalised to
                // `CancellationError` here: leaving it to `AppError.classify` produced
                // `.unknown(cancelled)`, which `safeApiCall` then handed back as a `.failure` —
                // exactly the "I closed the page and it still shows a network error" the module
                // promises not to do.
                if AppError.isCancellation(error) {
                    throw CancellationError()
                }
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

        // The task delegate is the only seam `URLSession` offers between "the server answered
        // 3xx" and "the request has already been re-sent". It is held in a local so it outlives
        // the `await`.
        let redirectGuard: SameOriginRedirectGuard? =
            redirectPolicy == .sameOrigin ? SameOriginRedirectGuard(initialURL: request.url) : nil
        let (data, response) =
            try await session.data(for: urlRequest, delegate: redirectGuard)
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

// MARK: - Off-origin redirect guard

/// "Same scheme and same host" — the rule behind `.sameOrigin`.
///
/// Ports are ignored: a different port on the same host is the same credentials audience and
/// the same "did these bytes come from where I asked" question. The scheme is **not** ignored:
/// following an `https` → `http` hop silently downgrades the transfer.
///
/// ⚠️ Same rule as `AppKitDownloadKit`'s `DownloadRedirectPolicy.isSameOrigin`
/// (`downloadkit/ios/Sources/AppKitDownloadKit/DownloadTransport.swift`), and the two are **deliberate
/// copies**: `AppKitDownloadKit` depends on `AppKitNet`, so a shared helper cannot live on this
/// side of that edge, and putting it in `AppKitCommon` would widen a Tier-1 capability module
/// for one predicate. Change both together — `grep -rn "isSameOrigin" ios/Sources`.
enum RedirectOrigin {
    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard
            let lhsScheme = lhs.scheme?.lowercased(),
            let rhsScheme = rhs.scheme?.lowercased(),
            let lhsHost = lhs.host?.lowercased(),
            let rhsHost = rhs.host?.lowercased()
        else {
            return false
        }
        return lhsScheme == rhsScheme && lhsHost == rhsHost
    }
}

/// The task delegate behind `HTTPRedirectPolicy.sameOrigin`: refuse the hop, so the request is
/// never sent to the new host and the `3xx` becomes the task's final response.
///
/// Returning `nil` from `willPerformHTTPRedirection` ("do not follow") is the whole mechanism —
/// it is deliberately *not* an error, because "the server pointed somewhere I will not go" is a
/// response the caller can inspect (`Location`, status), not a transport failure. `send` turns
/// it into `AppError.http(code:)` and `sendAcceptingHTTPErrors` hands back the response.
final class SameOriginRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let initialURL: URL

    init(initialURL: URL) {
        self.initialURL = initialURL
    }

    /// The decision, isolated so it can be asserted without a `URLSession` (see
    /// `HTTPRedirectPolicyTests`).
    func shouldFollow(_ target: URL) -> Bool {
        RedirectOrigin.isSameOrigin(initialURL, target)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url, shouldFollow(target) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
