import Foundation

/// A flat snapshot of everything the probes could read, with no judgement applied.
///
/// Split from the evaluation on purpose: gathering facts needs the platform (sandbox, dyld, the
/// embedded signature), judging them is a pure function. `swift test` on a macOS host can therefore
/// exercise the entire decision table by constructing this value directly, and
/// `IntegrityObservation.collect` — the only part that talks to `IntegrityProbing` — is exercised
/// with a fake prober.
public struct IntegrityObservation: Equatable, Sendable {
    public var existingPaths: Set<String>
    public var writablePaths: Set<String>
    public var openSchemes: Set<String>
    public var loadedImages: [String]
    public var forkSucceeded: Bool
    public var isDebuggable: Bool
    public var signing: SigningFacts?

    public init(
        existingPaths: Set<String> = [],
        writablePaths: Set<String> = [],
        openSchemes: Set<String> = [],
        loadedImages: [String] = [],
        forkSucceeded: Bool = false,
        isDebuggable: Bool = false,
        signing: SigningFacts? = nil
    ) {
        self.existingPaths = existingPaths
        self.writablePaths = writablePaths
        self.openSchemes = openSchemes
        self.loadedImages = loadedImages
        self.forkSucceeded = forkSucceeded
        self.isDebuggable = isDebuggable
        self.signing = signing
    }

    /// Asks `prober` every question in `JailbreakProbes.all` and records the positive answers.
    ///
    /// The catalogue is the loop, so a probe (or another candidate path inside a probe) added to the
    /// table is collected without touching this function — but it also means this function is the one
    /// place where "asked but not recorded" could hide a bug, which is why
    /// `IntegrityObservationTests` asserts each evidence kind independently.
    public static func collect(using prober: some IntegrityProbing) -> IntegrityObservation {
        var observation = IntegrityObservation()
        for probe in JailbreakProbes.all {
            switch probe.evidence {
            case let .paths(paths):
                for path in paths where prober.fileExists(path) {
                    observation.existingPaths.insert(path)
                }
            case let .writablePaths(paths):
                for path in paths where prober.canWrite(toPath: path) {
                    observation.writablePaths.insert(path)
                }
            case let .urlSchemes(schemes):
                for scheme in schemes where prober.canOpen(urlScheme: scheme) {
                    observation.openSchemes.insert(scheme)
                }
            case .loadedImage, .fork:
                continue
            }
        }
        observation.loadedImages = prober.loadedImagePaths()
        observation.forkSucceeded = prober.forkSucceeds()
        observation.isDebuggable = prober.isDebuggable()
        observation.signing = prober.signingFacts()
        return observation
    }
}
