import Foundation

/// What the operating system will say about the running binary's own signature.
///
/// Every field is optional-ish on purpose: iOS hands out only what the current build actually
/// carries. An App Store build has a team id but Apple's certificate; an ad-hoc simulator build has
/// neither; an unsigned host process has nothing at all. `SignatureVerifier` treats "missing" as
/// `.unknown`, never as "matches".
public struct SigningFacts: Equatable, Sendable {
    /// `CFBundleIdentifier` of the running bundle, falling back to the code-signing identifier.
    public let bundleIdentifier: String?
    /// Team identifier — from the signature when present, otherwise from the
    /// `com.apple.developer.team-identifier` / `application-identifier` entitlement.
    public let teamIdentifier: String?
    /// SHA-256 of each certificate in the signature, lowercase hex, no separators.
    public let certificateDigests: Set<String>
    /// The `application-identifier` entitlement (`TEAMID.bundle.id`), when the build carries one.
    /// It is the App-Store-safe corroboration of the team id: the entitlement survives re-signing
    /// even though the certificate does not.
    public let applicationIdentifier: String?

    public init(
        bundleIdentifier: String? = nil,
        teamIdentifier: String? = nil,
        certificateDigests: Set<String> = [],
        applicationIdentifier: String? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.certificateDigests = Set(certificateDigests.map(Self.normalizeDigest))
        self.applicationIdentifier = applicationIdentifier
    }

    /// Lowercase, no colons, no whitespace — the one canonical form both sides of a comparison use.
    ///
    /// `codesign -dvvv` prints `Certificate SHA-256 digest: 4A:1B:…`; a host pasting that into an
    /// expectation must not silently mismatch because of the formatting.
    public static func normalizeDigest(_ raw: String) -> String {
        raw.lowercased().replacingOccurrences(of: ":", with: "").filter { !$0.isWhitespace }
    }
}
