import XCTest
@testable import AppKitIntegrity

/// A prober whose every answer is scripted, so a whole report can be produced without touching the
/// real system. Kept in its own file because every suite uses it.
struct FakeIntegrityProber: IntegrityProbing {
    var existingPaths: Set<String> = []
    var writablePaths: Set<String> = []
    var openSchemes: Set<String> = []
    var loadedImages: [String] = []
    var forkSucceedsInFake = false
    var debuggable = false
    var signing: SigningFacts?
    /// Records what was asked, so a test can prove the collect step actually probes the catalogue.
    var asked = Asked()

    final class Asked: @unchecked Sendable {
        var paths: [String] = []
        var writablePaths: [String] = []
        var schemes: [String] = []
    }

    func fileExists(_ path: String) -> Bool {
        asked.paths.append(path)
        return existingPaths.contains(path)
    }

    func canWrite(toPath path: String) -> Bool {
        asked.writablePaths.append(path)
        return writablePaths.contains(path)
    }

    func canOpen(urlScheme scheme: String) -> Bool {
        asked.schemes.append(scheme)
        return openSchemes.contains(scheme)
    }

    func loadedImagePaths() -> [String] { loadedImages }

    func forkSucceeds() -> Bool { forkSucceedsInFake }

    func isDebuggable() -> Bool { debuggable }

    func signingFacts() -> SigningFacts? { signing }
}

extension SigningFacts {
    /// A convenient "signed by us" snapshot for tests: team + bundle + the entitlement that
    /// corroborates them.
    static func signed(
        bundleIdentifier: String? = "com.example.app",
        teamIdentifier: String? = "ABCDE12345",
        certificateDigests: Set<String> = [],
        applicationIdentifier: String? = "ABCDE12345.com.example.app"
    ) -> SigningFacts {
        SigningFacts(
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: teamIdentifier,
            certificateDigests: certificateDigests,
            applicationIdentifier: applicationIdentifier
        )
    }
}
