import Foundation

/// Every jailbreak probe this module knows about, with the weight it contributes.
///
/// This table *is* the detection policy — `JailbreakEvaluator` has no per-id knowledge of its own,
/// so adding or re-grading an indicator happens in exactly one place and the id, the evidence and
/// the weight can never drift apart.
///
/// ## Granularity: one id per *category*, not per path
///
/// Same choice as Android `:integritykit`: `jailbreak_path` covers every jailbreak artifact on disk
/// and `detail` names the one that was found. Twelve ids for twelve paths would tell a dashboard
/// nothing extra ("this device has a jailbreak artifact") while multiplying its cardinality by 12.
///
/// ## Choosing the weights
///
/// A jailbroken device can *hide* any of these (that is what jailbreak-detection bypass tweaks do),
/// so every probe is a false-negative machine. The weights are therefore about **false positives**
/// instead: how plausible is this on a clean device?
///
/// - **Files and URL schemes → `suspicious`.** A path can exist on a device that was jailbroken once
///   and not restored; a scheme can be registered by an app that is merely installed. Neither proves
///   the running process is compromised, and neither happens by accident.
/// - **Writable system directories, injected images, a successful `fork()` → `strong`.** The iOS
///   sandbox denies all three to an unmodified app. If one of them succeeds, *something* has already
///   changed the rules of this process — a different claim from "there is a Cydia icon".
public enum JailbreakProbes {
    /// What a probe looks at. Every case can hold more than one candidate; the first hit wins.
    public enum Evidence: Equatable, Sendable {
        case paths([String])
        case writablePaths([String])
        case urlSchemes([String])
        /// Matched case-insensitively as a substring of each loaded image path, so
        /// `FridaGadget.dylib` matches `frida`.
        case loadedImage(String)
        case fork
    }

    public struct Probe: Equatable, Sendable {
        public let id: String
        public let evidence: Evidence
        public let weight: IntegritySignalWeight

        public init(id: String, evidence: Evidence, weight: IntegritySignalWeight) {
            self.id = id
            self.evidence = evidence
            self.weight = weight
        }
    }

    public static let all: [Probe] = [
        // ── Files a jailbreak (or its package manager) leaves behind ──────────────
        Probe(
            id: IntegritySignalID.jailbreakPath,
            evidence: .paths([
                "/Applications/Cydia.app",
                "/Applications/Sileo.app",
                "/private/var/lib/apt",
                "/var/jb", // rootless jailbreaks (Dopamine, palera1n) live here
                "/usr/sbin/sshd",
                "/bin/bash",
                "/Library/MobileSubstrate/MobileSubstrate.dylib",
            ]),
            weight: .suspicious
        ),
        Probe(id: IntegritySignalID.fridaPath, evidence: .paths(["/usr/sbin/frida-server"]), weight: .suspicious),

        // ── URL schemes registered by jailbreak tooling ───────────────────────────
        // ⚠️ On iOS `canOpenURL` only answers for schemes listed in `LSApplicationQueriesSchemes`,
        // so a host that does not list these gets "no signal" — a false negative, never a false
        // positive. See the module doc's coverage gaps.
        Probe(
            id: IntegritySignalID.jailbreakUrlScheme,
            evidence: .urlSchemes(["cydia", "sileo", "zbra", "filza", "activator"]),
            weight: .suspicious
        ),

        // ── A system location the sandbox let us write to ─────────────────────────
        Probe(id: IntegritySignalID.systemWritable, evidence: .writablePaths(["/", "/private/etc"]), weight: .strong),

        // ── Code injected into this process (the `_dyld` image list) ──────────────
        Probe(id: IntegritySignalID.mapsFrida, evidence: .loadedImage("frida"), weight: .strong),
        Probe(id: IntegritySignalID.mapsSubstrate, evidence: .loadedImage("substrate"), weight: .strong),
        Probe(id: IntegritySignalID.mapsSubstitute, evidence: .loadedImage("substitute"), weight: .strong),
        Probe(id: IntegritySignalID.mapsEllekit, evidence: .loadedImage("ellekit"), weight: .strong),

        // ── Sandbox escape ────────────────────────────────────────────────────────
        // `fork()` is EPERM inside the sandbox; a successful one means the sandbox is gone. The
        // system prober deliberately never runs this off-device (`#if os(iOS) && !simulator`), so a
        // simulator/macOS run cannot manufacture this signal.
        Probe(id: IntegritySignalID.forkSucceeded, evidence: .fork, weight: .strong),
    ]

    /// Weight of a signal id, or `nil` when the id is not in the table.
    ///
    /// `nil` means "contributes nothing" (Android has the same rule): an id from a newer build must
    /// not be able to raise a confidence nobody reviewed.
    public static func weight(of id: String) -> IntegritySignalWeight? {
        all.first { $0.id == id }?.weight
    }
}
