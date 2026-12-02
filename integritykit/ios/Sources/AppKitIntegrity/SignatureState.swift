import Foundation

/// What a code-signature comparison concluded.
///
/// Three cases, and the third one is the important one: **`unknown` is not a pass.** A signature
/// that cannot be read is a fact about the environment (an unsigned/adhoc binary, a stripped
/// entitlements blob, a host that refuses `SecCode`), not evidence that the binary is the one you
/// signed. Callers that treat `unknown` as "fine" have turned this whole module into a no-op, which
/// is why the case exists instead of an `Optional<Bool>`.
public enum SignatureState: Equatable, Sendable {
    /// The running binary's identity is the expected one.
    case match
    /// The identity is readable and is *not* the expected one.
    ///
    /// `actual` / `expected` are the token set of the aspect that failed, in the fixed order
    /// `bundleIdentifier` → `teamIdentifier` → `certificateDigests`. One aspect per report: a
    /// mismatch is already an alarm, and mixing three value domains into one set would make the
    /// detail line unreadable in a log.
    case mismatch(actual: Set<String>, expected: Set<String>)
    /// Nothing could be compared, and the reason is the caller's to log.
    case unknown(reason: String)
}

extension SignatureState: CustomStringConvertible {
    public var description: String {
        switch self {
        case .match:
            return "match"
        case let .mismatch(actual, expected):
            return "mismatch(actual: \(actual.sorted()), expected: \(expected.sorted()))"
        case let .unknown(reason):
            return "unknown(\(reason))"
        }
    }
}
