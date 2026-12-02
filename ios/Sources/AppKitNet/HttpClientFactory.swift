import Foundation

/// Builds the shared `HttpClient`, and the derived clients that must **not** inherit the
/// standard timeouts.
///
/// Android `:core-net`'s `HttpClientFactory` exists to freeze one well-configured OkHttp
/// client. The iOS equivalent needs the same thing for a different reason: `URLSession`
/// configuration is cheap to mutate and easy to get wrong per call site, so the timeouts and
/// retry policy must be decided in exactly one place.
///
/// **Derive, don't mutate.** `AppKitDownloadKit` and the WebSocket client need "no overall
/// timeout", which is not a property the shared client can be changed into without breaking
/// every other request (that is ADR 0013's `downloadOkHttpClient()` / ADR 0012's
/// `webSocketOkHttpClient()` pattern). So this factory exposes separate live clients rather
/// than a settable property.
public final class HttpClientFactory {
    /// Default overall request timeout. A hard cap on the whole call, matching the intent of
    /// OkHttp's `callTimeout` in the Android factory.
    public static let defaultRequestTimeout: TimeInterval = 30
    /// Default idle timeout. Mirrors OkHttp's `readTimeout`.
    public static let defaultReadTimeout: TimeInterval = 15

    public let retryPolicy: RetryPolicy
    public let metricsSink: NetworkMetricsSink?
    /// Optional credential/tracing seam, handed to every client this factory builds.
    ///
    /// It is a parameter and not a settable property for the same reason the timeouts are
    /// derived rather than mutated: an interceptor swapped at runtime would leave already
    /// vended clients sending unauthenticated requests, and there would be no compile-time
    /// trace of it.
    public let requestInterceptor: (any HTTPRequestInterceptor)?
    /// What a `3xx` may do, for every client this factory vends.
    ///
    /// A factory-level decision (not a per-call one) for the same reason the timeouts are:
    /// "may this app's requests be moved to another origin" is a property of the host, not of
    /// one call site. Defaults to `.followAny` — see `HTTPRedirectPolicy` for the risk that
    /// default carries and why tightening it is an explicit choice.
    public let redirectPolicy: HTTPRedirectPolicy
    public let baseConfiguration: URLSessionConfiguration

    private lazy var sharedSession: URLSession = {
        let configuration = (baseConfiguration.copy() as? URLSessionConfiguration) ?? .default
        configuration.timeoutIntervalForRequest = Self.defaultReadTimeout
        configuration.timeoutIntervalForResource = Self.defaultRequestTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private lazy var longLivedSession: URLSession = {
        let configuration = (baseConfiguration.copy() as? URLSessionConfiguration) ?? .default
        // `Double.greatestFiniteMagnitude` is what `URLSession` documents as "no timeout".
        configuration.timeoutIntervalForRequest = Self.defaultReadTimeout
        configuration.timeoutIntervalForResource = Double.greatestFiniteMagnitude
        return URLSession(configuration: configuration)
    }()

    public init(
        retryPolicy: RetryPolicy = RetryPolicy(),
        metricsSink: NetworkMetricsSink? = nil,
        requestInterceptor: (any HTTPRequestInterceptor)? = nil,
        redirectPolicy: HTTPRedirectPolicy = .followAny,
        baseConfiguration: URLSessionConfiguration = .default
    ) {
        self.retryPolicy = retryPolicy
        self.metricsSink = metricsSink
        self.requestInterceptor = requestInterceptor
        self.redirectPolicy = redirectPolicy
        self.baseConfiguration = baseConfiguration
    }

    /// The ordinary client. Retries enabled, standard timeouts.
    public func httpClient() -> HttpClient {
        URLSessionHttpClient(
            session: sharedSession,
            retryPolicy: retryPolicy,
            metricsSink: metricsSink,
            requestInterceptor: requestInterceptor,
            redirectPolicy: redirectPolicy
        )
    }

    /// For transfers whose duration is unbounded by design (file downloads, long polls).
    ///
    /// Retry is **off**: the download queue implements its own attempt/backoff policy, and
    /// stacking the two multiplies retries exactly the way ADR 0013 describes. The request
    /// interceptor still applies: a download of a private file needs the same `Authorization`
    /// header as any other call, and a 401 there is healed the same way (once).
    public func longLivedHttpClient() -> HttpClient {
        URLSessionHttpClient(
            session: longLivedSession,
            retryPolicy: .disabled,
            metricsSink: metricsSink,
            requestInterceptor: requestInterceptor,
            redirectPolicy: redirectPolicy
        )
    }

    /// The raw session, for the few call sites that need `URLSessionTask` features no
    /// `HttpClient` method exposes (WebSocket upgrade, background downloads).
    public var urlSession: URLSession { sharedSession }

    /// The long-lived session, used by `WebSocketFactory` and `AppKitDownloadKit`.
    public var longLivedURLSession: URLSession { longLivedSession }
}
