import XCTest
@testable import AppKitIntegrity

/// The jailbreak grading table. Ids and weights live in `JailbreakProbes`; this suite pins the
/// *consequences* (which verdict a given fact produces), because that is what a host acts on.
///
/// Ids are **coarse by category**, matching `:integritykit` on the Android side: one id per kind of
/// evidence (`jailbreak_path`, `system_writable`, `maps_frida`…), with the variable part (which path,
/// which image) in `detail`. That is what keeps a cross-platform dashboard's cardinality bounded.
final class JailbreakEvaluatorTests: XCTestCase {
    func testNoEvidenceIsNone() {
        let observation = IntegrityObservation()
        XCTAssertEqual(JailbreakEvaluator.signals(for: observation), [])
        XCTAssertEqual(JailbreakEvaluator.confidence(for: []), .none)
    }

    func testCydiaOnDiskIsSuspiciousNotStrong() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(existingPaths: ["/Applications/Cydia.app"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.jailbreakPath])
        XCTAssertTrue(signals[0].detail.contains("/Applications/Cydia.app"))
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .suspicious)
    }

    func testRootlessJailbreakRootIsTheSameCategory() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(existingPaths: ["/var/jb"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.jailbreakPath])
        XCTAssertTrue(signals[0].detail.contains("/var/jb"))
    }

    func testSeveralJailbreakPathsStillProduceOneSignal() {
        // Per-path signals would blow up dashboard cardinality for no information gain: "which path"
        // is a log detail, not a grouping key.
        let signals = JailbreakEvaluator.signals(
            for: IntegrityObservation(existingPaths: ["/Applications/Cydia.app", "/usr/sbin/sshd", "/var/jb"])
        )
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.jailbreakPath])
        XCTAssertTrue(signals[0].detail.contains("/Applications/Cydia.app"), "the first match in catalogue order wins")
    }

    func testAFridaServerOnDiskHasItsOwnIdLikeAndroid() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(existingPaths: ["/usr/sbin/frida-server"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.fridaPath])
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .suspicious)
    }

    func testOpenJailbreakSchemeIsSuspicious() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(openSchemes: ["cydia"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.jailbreakUrlScheme])
        XCTAssertTrue(signals[0].detail.contains("cydia://"))
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .suspicious)
    }

    func testSeveralOpenSchemesStillProduceOneSignal() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(openSchemes: ["sileo", "cydia"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.jailbreakUrlScheme])
        XCTAssertTrue(signals[0].detail.contains("cydia://"), "the first match in catalogue order wins")
    }

    func testWritableSystemDirectoryIsStrong() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(writablePaths: ["/"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.systemWritable])
        XCTAssertTrue(signals[0].detail.contains("/"))
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .strong)
    }

    func testInjectedFridaImageIsStrong() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(loadedImages: ["/usr/lib/FridaGadget.dylib"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.mapsFrida])
        XCTAssertTrue(signals[0].detail.contains("FridaGadget"))
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .strong)
    }

    func testSubstrateImageIsStrong() {
        let signals = JailbreakEvaluator.signals(
            for: IntegrityObservation(loadedImages: ["/Library/MobileSubstrate/MobileSubstrate.dylib"])
        )
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.mapsSubstrate])
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .strong)
    }

    func testSubstituteImageIsStrong() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(loadedImages: ["/usr/lib/libsubstitute.dylib"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.mapsSubstitute])
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .strong)
    }

    func testSuccessfulForkIsStrong() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(forkSucceeded: true))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.forkSucceeded])
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .strong)
    }

    func testOneStrongIndicatorOutranksManySuspiciousOnes() {
        let observation = IntegrityObservation(
            existingPaths: ["/Applications/Cydia.app", "/usr/sbin/sshd", "/var/jb"],
            openSchemes: ["cydia", "sileo"],
            loadedImages: ["/usr/lib/libSystem.B.dylib", "/usr/lib/libellekit.dylib"]
        )
        let signals = JailbreakEvaluator.signals(for: observation)
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.jailbreakPath, IntegritySignalID.jailbreakUrlScheme, IntegritySignalID.mapsEllekit])
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .strong)
    }

    func testOrdinarySystemImagesProduceNothing() {
        let observation = IntegrityObservation(
            loadedImages: ["/usr/lib/libSystem.B.dylib", "/System/Library/Frameworks/UIKit.framework/UIKit", "/usr/lib/libobjc.A.dylib"]
        )
        XCTAssertEqual(JailbreakEvaluator.signals(for: observation), [])
        XCTAssertEqual(JailbreakEvaluator.confidence(for: []), .none)
    }

    func testImageMatchingIsCaseInsensitive() {
        let signals = JailbreakEvaluator.signals(for: IntegrityObservation(loadedImages: ["/usr/lib/ELleKit.dylib"]))
        XCTAssertEqual(signals.map(\.id), [IntegritySignalID.mapsEllekit])
    }

    func testAnIdOutsideTheVocabularyContributesNothing() {
        // Same rule as Android: a signal whose id is not in the table cannot raise a confidence
        // nobody reviewed. (It still appears in `signals` — the host decides what to do with it.)
        let signals = [IntegritySignal(id: "future.signal.from.a.newer.build", detail: "?")]
        XCTAssertEqual(JailbreakEvaluator.confidence(for: signals), .none)
    }

    // MARK: - The catalogue itself

    func testEveryProbeIdIsUniqueAndNonEmpty() {
        let ids = JailbreakProbes.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "duplicate signal id — the Android dashboard would merge two conditions")
        XCTAssertFalse(ids.contains(where: \.isEmpty))
    }

    func testTheVocabularyIsExactlyTheSharedOne() {
        let probed = Set(JailbreakProbes.all.map(\.id))
        let documented: Set<String> = [
            IntegritySignalID.jailbreakPath, IntegritySignalID.fridaPath, IntegritySignalID.jailbreakUrlScheme,
            IntegritySignalID.systemWritable, IntegritySignalID.mapsFrida, IntegritySignalID.mapsSubstrate,
            IntegritySignalID.mapsSubstitute, IntegritySignalID.mapsEllekit, IntegritySignalID.forkSucceeded,
        ]
        XCTAssertEqual(probed, documented, "an id exists in IntegritySignalID but no probe emits it (or vice versa)")
    }

    func testSignatureSignalIdsAreNotRootSignals() {
        // The signature family is emitted by `Integrity`, so it must not be in the root table —
        // otherwise a mismatch would also move `rootConfidence`, which is a different claim.
        XCTAssertNil(JailbreakProbes.weight(of: IntegritySignalID.signatureMismatch))
        XCTAssertNil(JailbreakProbes.weight(of: IntegritySignalID.signatureUnknown))
    }

    func testRootConfidenceRawValuesAreStableWireStrings() {
        XCTAssertEqual(RootConfidence.allCases.map(\.rawValue), ["none", "suspicious", "strong"])
    }
}
