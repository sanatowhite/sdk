import Foundation

/// The result of one `Integrity.check`.
///
/// A **report**, not a verdict on what to do: this module never blocks, never exits and never wipes
/// data. Deciding "log it", "mark the session", "disable a feature" or "do nothing" is the host's
/// call, and the whole point of returning evidence is that the host can choose a response that fits
/// its product instead of a library making a security decision for it.
public struct IntegrityReport: Equatable, Sendable {
    /// The signature comparison. `.unknown` means "could not compare", which is **not** a pass.
    public let signature: SignatureState
    /// `get-task-allow` on the running binary. A hint, not a boundary: it is `false` on the
    /// simulator too, where no entitlement is present at all.
    public let isDebuggable: Bool
    /// Always `nil` on iOS. Kept in the shape so that a host porting Android code compiles and reads
    /// the parity note instead of inventing an installer identity iOS does not expose.
    public let installerPackageName: String?
    /// How much jailbreak evidence was found, graded. See `JailbreakProbes` for the weights.
    public let rootConfidence: RootConfidence
    /// Every observation behind this report, in two families: `signature_*` (from the comparison —
    /// the definite fact) first, then the root/jailbreak ids in catalogue order. `rootConfidence`
    /// is derived from the root half **only**; signature signals never move it. Empty is normal.
    public let signals: [IntegritySignal]

    public init(
        signature: SignatureState,
        isDebuggable: Bool,
        installerPackageName: String? = nil,
        rootConfidence: RootConfidence,
        signals: [IntegritySignal] = []
    ) {
        self.signature = signature
        self.isDebuggable = isDebuggable
        self.installerPackageName = installerPackageName
        self.rootConfidence = rootConfidence
        self.signals = signals
    }

    /// `true` only for the two pieces of evidence worth acting on: a **readable** mismatch, or
    /// `strong` jailbreak evidence.
    ///
    /// `.unknown` is deliberately excluded. "I could not read the signature" and "the signature is
    /// wrong" are different facts, and folding them together would either bury real tampering or
    /// alarm every ad-hoc/simulator build. A host that wants to be strict reads `signature` itself.
    public var isCompromised: Bool {
        if case .mismatch = signature { return true }
        return rootConfidence == .strong
    }
}
