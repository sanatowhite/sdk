import Foundation

/// The one seam `AppKitNet` exposes for "someone else decorates my requests and heals a 401".
///
/// Why a protocol owned by this module instead of a `credentials:` parameter: the credential
/// type lives in `AppKitAuth`, and `AppKitNet` must stay usable by an app that never signs
/// anyone in (that is the same rule that keeps Android's `NetworkMetricsSink` and
/// `WebSocketTokenProvider` in `:core-net` rather than in `:core-telemetry` / `:core-auth`).
/// The implementation lives in `AppKitAuthNetBridge`; the two modules never see each other.
///
/// Two hooks, mirroring what OkHttp forces on Android to be two objects — `Interceptor`
/// (attach a token) and `Authenticator` (the token was rejected, go get a new one). Here both
/// live on the same adapter, so one protocol with two defaulted methods beats a second
/// initializer parameter and a second protocol for one implementer.
///
/// Both hooks are `async`: fetching a token is asynchronous, and Swift has no sanctioned
/// "block here, it's fine" equivalent of Android's deliberate `runBlocking` in
/// `AuthTokenAuthenticator`.
public protocol HTTPRequestInterceptor: AnyObject {
    /// Called once, before the first send. Returning the request unchanged sends it as-is.
    ///
    /// - Throws: propagated to the caller **unwrapped** (not classified into `AppError`) — a
    ///   credential failure is not a transport failure and must reach the caller as the
    ///   domain error it is.
    func decorate(_ request: HttpRequest) async throws -> HttpRequest

    /// Called when a response came back `401`, **at most once per `send`**.
    ///
    /// - Returns: a replacement request to send one more time, or `nil` to accept the 401 as
    ///   the final answer. Returning a request whose credentials are unchanged would just
    ///   earn another 401, so implementations are expected to return `nil` in that case.
    func authorizeRetry(for request: HttpRequest, response: HttpResponse) async throws -> HttpRequest?
}

extension HTTPRequestInterceptor {
    /// A tracing-only interceptor (adds headers, records timings) sends requests untouched.
    public func decorate(_ request: HttpRequest) async throws -> HttpRequest { request }

    /// An interceptor that only decorates never retries anything.
    public func authorizeRetry(
        for request: HttpRequest,
        response: HttpResponse
    ) async throws -> HttpRequest? { nil }
}
