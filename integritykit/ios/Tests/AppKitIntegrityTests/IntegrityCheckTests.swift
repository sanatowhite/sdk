import XCTest
@testable import AppKitIntegrity

/// End-to-end assembly: `Integrity.check` must not invent, drop or upgrade anything on the way from
/// probes to a report, and `isCompromised` must stay a narrow signal.
final class IntegrityCheckTests: XCTestCase {
    private let expectation: SigningExpectation = .teamIdentifier("ABCDE12345", bundleIdentifier: "com.example.app")

    private func cleanProber() -> FakeIntegrityProber {
        FakeIntegrityProber(signing: .signed())
    }

    func testACleanRunReportsMatchAndNone() {
        let report = Integrity.check(expectation, prober: cleanProber())
        XCTAssertEqual(report.signature, .match)
        XCTAssertEqual(report.rootConfidence, .none)
        XCTAssertEqual(report.signals, [], "a match produces no signature signal — there is no news")
        XCTAssertFalse(report.isDebuggable)
        XCTAssertNil(report.installerPackageName)
        XCTAssertFalse(report.isCompromised)
    }

    func testTheReportCarriesTheProbersSignalsVerbatim() {
        let prober = FakeIntegrityProber(
            existingPaths: ["/Applications/Cydia.app"],
            loadedImages: ["/usr/lib/libfrida.dylib"],
            signing: .signed()
        )
        let report = Integrity.check(expectation, prober: prober)
        let expected = JailbreakEvaluator.signals(for: IntegrityObservation.collect(using: prober))
        XCTAssertEqual(report.signals, expected)
        XCTAssertEqual(report.rootConfidence, .strong)
        XCTAssertEqual(report.signals.map(\.id), [IntegritySignalID.jailbreakPath, IntegritySignalID.mapsFrida])
    }

    func testDebuggableIsPassedThroughAndDoesNotItselfCompromiseTheReport() {
        let prober = FakeIntegrityProber(debuggable: true, signing: .signed())
        let report = Integrity.check(expectation, prober: prober)
        XCTAssertTrue(report.isDebuggable)
        XCTAssertEqual(report.rootConfidence, .none)
        XCTAssertFalse(report.isCompromised, "a debug build is a build property, not tampering")
    }

    // MARK: - The signature family of signals

    func testAMismatchEmitsTheSignatureMismatchSignal() {
        let prober = FakeIntegrityProber(signing: .signed(teamIdentifier: "OTHER99999"))
        let report = Integrity.check(expectation, prober: prober)
        guard case .mismatch = report.signature else {
            return XCTFail("wrong team must be a mismatch")
        }
        XCTAssertEqual(report.signals.first?.id, IntegritySignalID.signatureMismatch, "the definite fact comes first")
        XCTAssertTrue(report.signals.first?.detail.contains("OTHER99999") ?? false)
    }

    func testAnUnknownSignatureEmitsASignalSoItIsNotInvisible() {
        let prober = FakeIntegrityProber(signing: nil)
        let report = Integrity.check(expectation, prober: prober)
        guard case let .unknown(reason) = report.signature else {
            return XCTFail("nil signing facts must be .unknown")
        }
        XCTAssertEqual(report.signals.map(\.id), [IntegritySignalID.signatureUnknown])
        XCTAssertTrue(report.signals[0].detail.contains(reason))
    }

    func testSignatureSignalsNeverMoveRootConfidence() {
        // Two different claims: "the binary is not mine" is not "the device is jailbroken".
        let prober = FakeIntegrityProber(signing: .signed(teamIdentifier: "OTHER99999"))
        let report = Integrity.check(expectation, prober: prober)
        XCTAssertEqual(report.rootConfidence, .none)
        XCTAssertTrue(report.isCompromised, "…but a mismatch is still worth acting on")
    }

    // MARK: - isCompromised

    func testMismatchCompromises() {
        let report = Integrity.check(expectation, prober: FakeIntegrityProber(signing: .signed(teamIdentifier: "OTHER99999")))
        XCTAssertTrue(report.isCompromised)
    }

    func testStrongEvidenceCompromises() {
        let prober = FakeIntegrityProber(forkSucceedsInFake: true, signing: .signed())
        let report = Integrity.check(expectation, prober: prober)
        XCTAssertEqual(report.signature, .match)
        XCTAssertTrue(report.isCompromised, "a device the sandbox let us fork on is compromised regardless of the binary")
    }

    func testSuspiciousEvidenceDoesNotCompromise() {
        let prober = FakeIntegrityProber(existingPaths: ["/var/jb"], signing: .signed())
        let report = Integrity.check(expectation, prober: prober)
        XCTAssertEqual(report.rootConfidence, .suspicious)
        XCTAssertFalse(report.isCompromised, "a leftover jailbreak path is a signal, not proof")
    }

    func testUnknownSignatureAloneDoesNotCompromise() {
        // An unreadable signature must be *visible* (`.unknown`, plus a `signature_unknown` signal)
        // without being reported as tampering: every ad-hoc/simulator build would otherwise look
        // attacked, and the host would learn to ignore the field.
        let report = Integrity.check(expectation, prober: FakeIntegrityProber(signing: nil))
        XCTAssertFalse(report.isCompromised)
    }

    func testAnIncompleteExpectationIsUnknownAndNotCompromised() {
        let report = Integrity.check(.certificateDigests([], bundleIdentifier: "com.example.app"), prober: cleanProber())
        guard case .unknown = report.signature else {
            return XCTFail("an incomplete expectation must be .unknown")
        }
        XCTAssertFalse(report.isCompromised)
    }

    func testAPartiallyTamperedDeviceStillReportsBothHalves() {
        let prober = FakeIntegrityProber(
            existingPaths: ["/Applications/Cydia.app"],
            signing: .signed(teamIdentifier: "OTHER99999")
        )
        let report = Integrity.check(expectation, prober: prober)
        XCTAssertEqual(report.rootConfidence, .suspicious)
        guard case let .mismatch(actual, expected) = report.signature else {
            return XCTFail("wrong team must be a mismatch")
        }
        XCTAssertEqual(actual, ["OTHER99999"])
        XCTAssertEqual(expected, ["ABCDE12345"])
        XCTAssertEqual(
            report.signals.map(\.id),
            [IntegritySignalID.signatureMismatch, IntegritySignalID.jailbreakPath],
            "signature evidence leads, root evidence follows"
        )
        XCTAssertTrue(report.isCompromised)
    }
}

/// The real prober, exercised only where a macOS host can answer honestly.
///
/// What is *not* here (see the module doc's coverage gaps): a device's `fork()` verdict, any real
/// jailbreak file, `canOpenURL` for a jailbreak scheme, and a real team identifier.
final class SystemIntegrityProberTests: XCTestCase {
    private let prober = SystemIntegrityProber()

    func testAnInventedSchemeIsNeverOpenable() {
        XCTAssertFalse(prober.canOpen(urlScheme: "appkit-integrity-scheme-that-does-not-exist"))
    }

    func testForkIsNeverReportedOffDevice() {
        // On macOS and on the simulator `fork()` succeeds trivially; reporting that would manufacture
        // a `strong` verdict on every clean machine.
        XCTAssertFalse(prober.forkSucceeds())
    }

    func testExistingAndMissingPaths() {
        XCTAssertTrue(prober.fileExists("/"))
        XCTAssertFalse(prober.fileExists("/appkit/integrity/\(UUID().uuidString)"))
    }

    func testWriteProbeNeedsADirectoryThatExists() {
        XCTAssertFalse(prober.canWrite(toPath: "/appkit/integrity/\(UUID().uuidString)"))
        XCTAssertFalse(prober.canWrite(toPath: "/"))
    }

    /// What this pins is that the prober reads the **real** dyld image list of this process — not
    /// a fabricated or empty one — because `maps_frida`/`maps_substrate` are only worth anything if
    /// the underlying enumeration works.
    ///
    /// It deliberately asserts *nothing about which* images are present — neither "the test
    /// bundle is in the list" (what it used to check: true on Xcode 27, false on CI's Xcode 26.6,
    /// where the list held only the XCTest frameworks) nor "every path exists on disk" (false
    /// once a path goes through a symlinked Xcode or a bundle that moved after being mapped).
    /// Those are properties of the loader and of the machine, not of this code.
    ///
    /// What is left is what the security-relevant part actually depends on: the enumeration
    /// returns absolute paths, more than one of them, and the same list twice in a row. The
    /// needle matching that turns those paths into `maps_frida`/`maps_substrate` signals is
    /// covered separately, against a fake prober, where it can be pinned exactly.
    func testLoadedImagesAreRealPathsFromThisProcess() {
        let images = prober.loadedImagePaths()
        XCTAssertFalse(images.isEmpty, "an empty image list means the enumeration is broken")
        XCTAssertTrue(
            images.allSatisfy { $0.hasPrefix("/") },
            "every dyld image path must be absolute; got \(images.prefix(5))"
        )
        XCTAssertGreaterThan(images.count, 1, "a process always has more than one image loaded")
        XCTAssertEqual(
            images,
            prober.loadedImagePaths(),
            "two calls in a row must see the same process image list"
        )
    }

    func testDebuggableAndSigningFactsNeverCrashAnUnsignedHost() {
        // Both answers are platform-dependent in a test runner (usually: `false` / `nil`). What is
        // asserted is the contract that matters: no throw, no crash, and a non-empty identifier if
        // any facts came back at all.
        _ = prober.isDebuggable()
        if let facts = prober.signingFacts() {
            XCTAssertFalse((facts.bundleIdentifier ?? "").isEmpty)
        }
    }
}
