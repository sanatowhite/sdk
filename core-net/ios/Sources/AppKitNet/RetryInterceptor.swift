import Foundation

/// Retry policy + the decision logic.
///
/// Mirrors Android `:core-net`'s `RetryInterceptor` exactly in *behaviour*, because that
/// behaviour is the interesting part and it must not drift between platforms:
///
/// - only **idempotent** methods are retried — retrying a `POST` that already partially
///   executed can create duplicate side effects;
/// - `5xx` → exponential backoff, capped;
/// - `429` → honour `Retry-After` when the server sends a usable integer of seconds.
///
/// The decision is split out into a pure function (`decide`) so it is unit-testable
/// without sleeping or a network. The `URLSession` client is the only thing that actually
/// awaits the delay.
public struct RetryPolicy: Equatable, Sendable {
    public var maxRetries: Int
    public var baseDelaySeconds: Double
    public var maxDelaySeconds: Double
    public var idempotentMethods: Set<HTTPMethod>

    public init(
        maxRetries: Int = 3,
        baseDelaySeconds: Double = 0.5,
        maxDelaySeconds: Double = 8,
        idempotentMethods: Set<HTTPMethod> = [.get, .head, .options, .put, .delete]
    ) {
        self.maxRetries = maxRetries
        self.baseDelaySeconds = baseDelaySeconds
        self.maxDelaySeconds = maxDelaySeconds
        self.idempotentMethods = idempotentMethods
    }

    /// No retries at all — the shape `AppKitDownloadKit` uses, because its own queue
    /// already implements attempt/backoff. Stacking the two multiplies retries (ADR 0013).
    public static let disabled = RetryPolicy(maxRetries: 0)
}

public enum RetryDecision: Equatable, Sendable {
    case stop
    case retry(afterSeconds: Double)
}

/// The retry brain. Named after the Android interceptor it mirrors even though nothing is
/// literally "intercepted" here — the name keeps the cross-platform mapping obvious.
public struct RetryInterceptor: Sendable {
    public let policy: RetryPolicy

    public init(policy: RetryPolicy = RetryPolicy()) {
        self.policy = policy
    }

    /// - Parameters:
    ///   - method: the request's method; drives the idempotency rule.
    ///   - attempt: how many retries have already been performed (0 on the first response).
    ///   - status: the response status just received.
    ///   - retryAfterHeader: the raw `Retry-After` value, if the server sent one.
    public func decide(
        method: HTTPMethod,
        attempt: Int,
        status: Int,
        retryAfterHeader: String? = nil
    ) -> RetryDecision {
        guard attempt < policy.maxRetries else { return .stop }
        guard policy.idempotentMethods.contains(method) else { return .stop }
        if status == 429 {
            if let seconds = Self.retryAfterSeconds(retryAfterHeader) {
                // Same ceiling as the local backoff, and the same rule Android's interceptor
                // applies. The header is attacker-controlled: honouring it unbounded parks a
                // request for as long as the server feels like (a "Retry-After: 3600" is an hour
                // of silence), and past ~1.8e10 seconds the conversion to sleep units traps.
                // A host that genuinely wants to wait longer raises `maxDelaySeconds`.
                return .retry(afterSeconds: min(seconds, policy.maxDelaySeconds))
            }
            return .retry(afterSeconds: exponentialBackoff(attempt: attempt))
        }
        if (500...599).contains(status) {
            return .retry(afterSeconds: exponentialBackoff(attempt: attempt))
        }
        return .stop
    }

    /// `base * 2^attempt`, clamped to `maxDelaySeconds`.
    public func exponentialBackoff(attempt: Int) -> Double {
        let exponent = pow(2.0, Double(max(0, attempt)))
        return min(policy.baseDelaySeconds * exponent, policy.maxDelaySeconds)
    }

    /// `Retry-After` may be a delay in seconds or an HTTP date. Only the **integer** seconds form
    /// is honoured (and `decide` clamps the result to `maxDelaySeconds`) — same restriction as the Android interceptor (`toLongOrNull`), so both
    /// platforms make the same decision against the same server. The HTTP-date form, a fractional
    /// value (`12.5`) and anything else fall through to the local backoff rather than being
    /// guessed at.
    public static func retryAfterSeconds(_ raw: String?) -> Double? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return nil
        }
        guard let seconds = Int(raw), seconds >= 0 else { return nil }
        return Double(seconds)
    }
}
