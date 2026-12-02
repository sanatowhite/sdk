import Foundation

/// The identity a host expects the running binary to have.
///
/// iOS has **two** realistic ways to name "the binary I signed", and which one is available depends
/// entirely on how the app reaches the device:
///
/// - `.teamIdentifier` — the App Store case, and the only one that works there. Distribution
///   re-signs the app with an Apple certificate, so the certificate you shipped is gone; what
///   survives is *your team id*, plus the bundle id and the `application-identifier` entitlement
///   prefix. This is the mode to use for anything that ships through the store.
/// - `.certificateDigests` — the enterprise / internal / MDM case, where the signing certificate is
///   yours and stays yours. It is strictly stronger evidence and strictly less available.
///
/// The bundle identifier is **not** optional in either mode. Team-only comparison would accept any
/// other app from the same team, which is exactly the substitution this check exists to catch.
///
/// An incomplete expectation never degrades into a pass: `SignatureVerifier` reports `.unknown` for
/// it, because "somebody forgot to configure this" must not read as "the binary is fine".
public struct SigningExpectation: Equatable, Sendable {
    public enum Requirement: Equatable, Sendable {
        /// Uppercase team identifier as it appears in the developer portal (`ABCDE12345`).
        case teamIdentifier(String)
        /// SHA-256 of the DER-encoded certificate(s). `codesign` prints these with colons and in
        /// uppercase; both forms are accepted and normalised (`SigningFacts.normalizeDigest`).
        case certificateDigests(Set<String>)
    }

    public let bundleIdentifier: String
    public let requirement: Requirement

    public init(bundleIdentifier: String, requirement: Requirement) {
        self.bundleIdentifier = bundleIdentifier
        switch requirement {
        case let .teamIdentifier(team):
            self.requirement = .teamIdentifier(team)
        case let .certificateDigests(digests):
            self.requirement = .certificateDigests(Set(digests.map(SigningFacts.normalizeDigest)))
        }
    }

    public static func teamIdentifier(_ team: String, bundleIdentifier: String) -> SigningExpectation {
        SigningExpectation(bundleIdentifier: bundleIdentifier, requirement: .teamIdentifier(team))
    }

    public static func certificateDigests(_ digests: Set<String>, bundleIdentifier: String) -> SigningExpectation {
        SigningExpectation(bundleIdentifier: bundleIdentifier, requirement: .certificateDigests(digests))
    }

    /// `nil` when this expectation can be verified; otherwise the reason it cannot.
    ///
    /// This is the single place that decides "is this expectation usable", so `SignatureVerifier`
    /// cannot grow a second, drifting opinion about it.
    public var incompletenessReason: String? {
        if bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "expectation is incomplete: no expected bundle identifier (a missing configuration must not become a pass)"
        }
        switch requirement {
        case let .teamIdentifier(team):
            if team.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "expectation is incomplete: an empty team identifier cannot be compared"
            }
            return nil
        case let .certificateDigests(digests):
            let usable = digests.filter { !$0.isEmpty }
            if usable.isEmpty {
                return "expectation is incomplete: no certificate digests were given (use .teamIdentifier for App Store builds)"
            }
            return nil
        }
    }
}
