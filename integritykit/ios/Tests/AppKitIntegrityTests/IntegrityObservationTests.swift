import XCTest
@testable import AppKitIntegrity

/// `collect` is the one piece of non-pure code in the pipeline: it decides which questions to ask.
/// A probe that is in the catalogue but not asked (or asked and not recorded) shows up as a silent
/// "none" verdict, which is the worst failure mode this module has — so each evidence kind is
/// asserted separately here.
final class IntegrityObservationTests: XCTestCase {
    func testCollectAsksEveryPathInTheCatalogue() {
        let prober = FakeIntegrityProber()
        _ = IntegrityObservation.collect(using: prober)
        let expectedPaths = JailbreakProbes.all.flatMap { probe -> [String] in
            if case let .paths(paths) = probe.evidence { return paths }
            return []
        }
        let expectedWritable = JailbreakProbes.all.flatMap { probe -> [String] in
            if case let .writablePaths(paths) = probe.evidence { return paths }
            return []
        }
        XCTAssertEqual(prober.asked.paths, expectedPaths)
        XCTAssertEqual(prober.asked.writablePaths, expectedWritable)
        XCTAssertEqual(prober.asked.schemes, ["cydia", "sileo", "zbra", "filza", "activator"])
    }

    func testCollectRecordsOnlyThePositiveAnswers() {
        let prober = FakeIntegrityProber(
            existingPaths: ["/Applications/Cydia.app", "/not/in/the/catalogue"],
            writablePaths: ["/private/etc"],
            openSchemes: ["zbra"],
            loadedImages: ["/usr/lib/libsubstitute.dylib"],
            forkSucceedsInFake: true,
            debuggable: true,
            signing: .signed()
        )
        let observation = IntegrityObservation.collect(using: prober)
        // A path the catalogue never asked about cannot appear in the snapshot.
        XCTAssertEqual(observation.existingPaths, ["/Applications/Cydia.app"])
        XCTAssertEqual(observation.writablePaths, ["/private/etc"])
        XCTAssertEqual(observation.openSchemes, ["zbra"])
        XCTAssertEqual(observation.loadedImages, ["/usr/lib/libsubstitute.dylib"])
        XCTAssertTrue(observation.forkSucceeded)
        XCTAssertTrue(observation.isDebuggable)
        XCTAssertEqual(observation.signing, .signed())
    }

    func testCollectOnASilentProberIsEmptyButStillAsks() {
        let prober = FakeIntegrityProber()
        let observation = IntegrityObservation.collect(using: prober)
        XCTAssertEqual(observation, IntegrityObservation())
        XCTAssertFalse(prober.asked.paths.isEmpty)
    }
}
