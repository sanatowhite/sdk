import Foundation

/// Compares a `SigningFacts` snapshot with the host's `SigningExpectation`.
///
/// Pure: no `SecCode`, no `Bundle`, no I/O. That is what makes the whole comparison table testable
/// on a macOS host, and it is also what lets a host verify a snapshot it collected elsewhere (a
/// server-side report, a log line) without running the probes again.
///
/// ## Why this is not "compare the certificate like Android does"
///
/// Android's `integritykit` compares the signing certificate's SHA-256, because an APK keeps its
/// certificate through distribution. An **iOS App Store build does not**: the store re-signs the
/// app with an Apple certificate, so a certificate comparison would fail for every single customer.
/// What survives is the team identifier, the bundle identifier, and the `application-identifier`
/// entitlement prefix. Hence two modes, and a documented reason for each.
public enum SignatureVerifier {
    /// Never throws: every unreadable input becomes `.unknown` with a reason.
    public static func verify(_ facts: SigningFacts?, against expectation: SigningExpectation) -> SignatureState {
        // 1. A half-written expectation is *unknown*, never a pass. One place decides this.
        if let reason = expectation.incompletenessReason {
            return .unknown(reason: reason)
        }
        // 2. No signature to read at all (unsigned host process, platform refused SecCode).
        guard let facts else {
            return .unknown(reason: "no code-signing facts for this process — it is unsigned, or the platform does not expose SecCode for it")
        }
        // 3. The bundle identifier is mandatory in both modes, and it is checked first because it is
        //    the aspect that makes "another app from the same team" fail.
        guard let actualBundle = facts.bundleIdentifier, !actualBundle.isEmpty else {
            return .unknown(reason: "the running binary's bundle identifier could not be read")
        }
        if actualBundle.lowercased() != expectation.bundleIdentifier.lowercased() {
            return .mismatch(actual: [actualBundle], expected: [expectation.bundleIdentifier])
        }

        switch expectation.requirement {
        case let .teamIdentifier(expectedTeam):
            guard let actualTeam = facts.teamIdentifier, !actualTeam.isEmpty else {
                return .unknown(reason: "team identifier unreadable — ad-hoc and simulator builds carry none, so a match cannot be proven")
            }
            if actualTeam.uppercased() != expectedTeam.uppercased() {
                return .mismatch(actual: [actualTeam], expected: [expectedTeam])
            }
            // The entitlement prefix is the corroborating half: it is what survives an App Store
            // re-sign, so a disagreement between signature team and entitlement prefix means the
            // binary was rewritten rather than rebuilt.
            if let applicationIdentifier = facts.applicationIdentifier, !applicationIdentifier.isEmpty {
                let prefix = applicationIdentifier.split(separator: ".", maxSplits: 1).first.map(String.init) ?? applicationIdentifier
                if prefix.uppercased() != expectedTeam.uppercased() {
                    return .mismatch(actual: [prefix], expected: [expectedTeam])
                }
            }
            return .match

        case let .certificateDigests(expectedDigests):
            guard !facts.certificateDigests.isEmpty else {
                return .unknown(reason: "no certificate in the running binary's signature — ad-hoc builds have none, so the certificate comparison cannot run")
            }
            if facts.certificateDigests.isDisjoint(with: expectedDigests) {
                return .mismatch(actual: facts.certificateDigests, expected: expectedDigests)
            }
            return .match
        }
    }
}
