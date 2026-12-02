import Foundation

/// The entry point: run every probe once, compare the signature, hand back a report.
///
/// ```swift
/// let report = Integrity.check(
///     .teamIdentifier("ABCDE12345", bundleIdentifier: "com.example.app")
/// )
/// ```
///
/// Deliberately a free function over an injected prober rather than a class with state: the run is
/// idempotent, cheap enough to do at launch and again on resume, and `Sendable` inputs mean a host
/// can run it off the main thread.
///
/// ## What this module is not
///
/// This is **not a security boundary.** It raises the cost of a casual repack or a casual jailbroken
/// device, and it produces a signal a host can log or gate on. A determined attacker with a jailbreak
/// bypass tweak or a patched binary defeats every check here — that is true of every client-side
/// integrity check on iOS, including Apple's own. Treat the output as telemetry with an opinion.
public enum Integrity {
    /// Never throws, never blocks the caller on user interaction, never prompts.
    ///
    /// - Parameters:
    ///   - expectation: what this build's identity should be. An incomplete expectation yields
    ///     `.unknown` — a missing configuration can never turn into a pass.
    ///   - prober: the system seam. Inject a fake in tests; the default reads the real system.
    public static func check(
        _ expectation: SigningExpectation,
        prober: IntegrityProbing = SystemIntegrityProber()
    ) -> IntegrityReport {
        let observation = IntegrityObservation.collect(using: prober)
        let rootSignals = JailbreakEvaluator.signals(for: observation)
        let signature = SignatureVerifier.verify(observation.signing, against: expectation)
        return IntegrityReport(
            signature: signature,
            isDebuggable: observation.isDebuggable,
            // iOS exposes no installer identity: App Store vs TestFlight vs enterprise is not
            // queryable at runtime (the receipt points at the store, and App Store builds carry no
            // embedded profile). Always nil, documented in the module doc's differences table.
            installerPackageName: nil,
            // Derived from the root half only — a signature mismatch is a different claim from
            // "this device is jailbroken", and folding them together would corrupt both numbers.
            rootConfidence: JailbreakEvaluator.confidence(for: rootSignals),
            // Signature evidence first (it is the definite fact), root evidence in catalogue order.
            signals: signatureSignals(for: signature) + rootSignals
        )
    }

    /// A `match` produces nothing (there is no news); a `mismatch` produces the id worth paging
    /// someone; an `unknown` produces a signal too — otherwise "we could not read it" would be
    /// invisible in the very list of observations the host reports on.
    private static func signatureSignals(for state: SignatureState) -> [IntegritySignal] {
        switch state {
        case .match:
            return []
        case let .mismatch(actual, expected):
            return [
                IntegritySignal(
                    id: IntegritySignalID.signatureMismatch,
                    detail: "signed by \(actual.sorted().joined(separator: ",")) expected \(expected.sorted().joined(separator: ","))"
                ),
            ]
        case let .unknown(reason):
            return [IntegritySignal(id: IntegritySignalID.signatureUnknown, detail: reason)]
        }
    }
}
