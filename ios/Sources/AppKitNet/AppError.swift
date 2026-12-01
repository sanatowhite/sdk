import Foundation

/// The precise, classified network-layer error.
///
/// Mirrors Android `:core-net`'s `AppError` sealed class. `:core-common`'s `AppResult.Failure`
/// only carries `any Error` on purpose; this type is what actually ends up there once the
/// network layer has classified the cause.
///
/// Modelled as a struct + `Kind` enum rather than a Swift `enum` with associated errors:
/// a struct lets tests assert `error.kind == .timeout` without pattern-matching away an
/// associated value, and it keeps `code`/`body`/`underlying` accessible without a `switch`
/// at every read site.
public struct AppError: Error {
    public enum Kind: String, Equatable, Sendable {
        /// Non-2xx HTTP status. `code` carries the status, `body` the (truncated) response body.
        case http
        case timeout
        case noConnectivity
        /// TLS/SSL handshake or certificate failure.
        case ssl
        /// The response could not be decoded into the expected shape.
        case serialization
        case unknown
    }

    public let kind: Kind
    /// HTTP status code, only set for `.http`.
    public let code: Int?
    /// Response body, only set for `.http`. Truncated — see `AppError.bodyTruncationLimit`.
    public let body: String?
    public let underlying: (any Error)?

    public init(
        kind: Kind,
        code: Int? = nil,
        body: String? = nil,
        underlying: (any Error)? = nil
    ) {
        self.kind = kind
        self.code = code
        self.body = body
        self.underlying = underlying
    }

    /// Bodies are capped so a misbehaving endpoint returning an HTML error page cannot be
    /// kept alive by every `AppResult` in a view model.
    public static let bodyTruncationLimit = 4 * 1024

    public static func http(code: Int, body: String? = nil) -> AppError {
        AppError(kind: .http, code: code, body: truncate(body))
    }

    public static func timeout(_ underlying: any Error) -> AppError {
        AppError(kind: .timeout, underlying: underlying)
    }

    public static func noConnectivity(_ underlying: any Error) -> AppError {
        AppError(kind: .noConnectivity, underlying: underlying)
    }

    public static func ssl(_ underlying: any Error) -> AppError {
        AppError(kind: .ssl, underlying: underlying)
    }

    public static func serialization(_ underlying: any Error) -> AppError {
        AppError(kind: .serialization, underlying: underlying)
    }

    public static func unknown(_ underlying: any Error) -> AppError {
        AppError(kind: .unknown, underlying: underlying)
    }

    /// `true` for statuses a caller may reasonably treat as "the server is broken, try later".
    public var isRetryableStatus: Bool {
        guard let code else { return false }
        return (500...599).contains(code)
    }

    /// `true` when `error` means "this work was cancelled", in **either** shape it arrives in on
    /// Apple platforms: Swift's own `CancellationError`, or the `URLError(.cancelled)` that
    /// `URLSession`'s async APIs actually throw when the enclosing task is cancelled.
    ///
    /// Both shapes are real — a `data(for:)` cancelled mid-flight produces the `URLError` one, not
    /// `CancellationError` — and the two call sites that must never let cancellation become a
    /// value check here rather than each pattern-matching their own way:
    /// `URLSessionHttpClient` (never retry it, never classify it) and `safeApiCall` (re-throw it
    /// instead of returning `.failure`). A helper that answers only the Swift shape would leave the
    /// interesting case — the cancelled real request — silently classified as `AppError.unknown`.
    public static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private static func truncate(_ body: String?) -> String? {
        guard let body, body.count > bodyTruncationLimit else { return body }
        return String(body.prefix(bodyTruncationLimit)) + "…"
    }

    /// Classifies an arbitrary thrown error from `URLSession`/`URLSessionTask` into an `AppError`.
    ///
    /// Already-classified errors pass through untouched — wrapping an `AppError` in another
    /// `AppError` would lose the original classification.
    public static func classify(_ error: any Error) -> AppError {
        if let appError = error as? AppError { return appError }
        if error is CancellationError { return AppError(kind: .unknown, underlying: error) }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return .timeout(urlError)
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .dataNotAllowed,
                 .internationalRoamingOff:
                return .noConnectivity(urlError)
            case .secureConnectionFailed,
                 .serverCertificateUntrusted,
                 .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .clientCertificateRejected,
                 .clientCertificateRequired,
                 .appTransportSecurityRequiresSecureConnection:
                return .ssl(urlError)
            default:
                return .unknown(urlError)
            }
        }
        if error is DecodingError {
            return .serialization(error)
        }
        return .unknown(error)
    }
}

extension AppError: LocalizedError {
    public var errorDescription: String? {
        switch kind {
        case .http: return "HTTP \(code ?? -1)"
        case .timeout: return "The request timed out."
        case .noConnectivity: return "No network connectivity."
        case .ssl: return "Secure connection failed."
        case .serialization: return "The response could not be read."
        case .unknown: return underlying?.localizedDescription ?? "Unknown error."
        }
    }
}
