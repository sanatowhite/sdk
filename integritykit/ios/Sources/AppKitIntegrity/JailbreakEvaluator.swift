import Foundation

/// Turns a fact snapshot into signals and a confidence grade. Pure — no I/O, no globals.
///
/// This is the whole "detection policy" surface, and it is deliberately small: the catalogue
/// (`JailbreakProbes.all`) supplies ids and weights, this type only decides which of them fired and
/// what that adds up to.
public enum JailbreakEvaluator {
    /// One signal per fired probe, in catalogue order (so the report is stable across runs).
    ///
    /// At most one signal per probe: a device with Cydia *and* `/var/jb` *and* `sshd` reports one
    /// `jailbreak_path` whose detail names the first match, not three rows.
    public static func signals(for observation: IntegrityObservation) -> [IntegritySignal] {
        JailbreakProbes.all.compactMap { probe in
            guard let detail = match(probe.evidence, in: observation) else { return nil }
            return IntegritySignal(id: probe.id, detail: detail)
        }
    }

    /// `strong` beats `suspicious` beats `none`; one strong indicator is enough.
    ///
    /// An id outside the vocabulary contributes nothing (same rule as Android): a future producer
    /// has to add it to the table in the same change, and until then it cannot silently escalate a
    /// report.
    public static func confidence(for signals: [IntegritySignal]) -> RootConfidence {
        let contributions = signals.compactMap { JailbreakProbes.weight(of: $0.id) }
        if contributions.contains(.strong) { return .strong }
        return contributions.isEmpty ? .none : .suspicious
    }

    // MARK: - Private

    /// Returns the human-readable detail when the probe fired, `nil` when it did not.
    ///
    /// The detail always names the *evidence* (the path, the scheme, the image that matched) rather
    /// than a verdict, because the report is meant to be pasteable into a support ticket.
    private static func match(_ evidence: JailbreakProbes.Evidence, in observation: IntegrityObservation) -> String? {
        switch evidence {
        case let .paths(paths):
            guard let hit = paths.first(where: observation.existingPaths.contains) else { return nil }
            return "found \(hit)"
        case let .writablePaths(paths):
            guard let hit = paths.first(where: observation.writablePaths.contains) else { return nil }
            return "\(hit) is writable by this process"
        case let .urlSchemes(schemes):
            guard let hit = schemes.first(where: observation.openSchemes.contains) else { return nil }
            return "\(hit):// is openable"
        case let .loadedImage(needle):
            guard let image = observation.loadedImages.first(where: { $0.lowercased().contains(needle.lowercased()) }) else {
                return nil
            }
            return "loaded image matches \"\(needle)\": \(image)"
        case .fork:
            return observation.forkSucceeded ? "fork() reported success — the sandbox should have denied it" : nil
        }
    }
}
