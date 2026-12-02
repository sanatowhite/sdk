import XCTest
@testable import AppKitBackupKit

private final class CountingPassphraseProvider: PassphraseProvider {
    let value: Data
    private(set) var calls = 0

    init(_ value: String) {
        self.value = Data(value.utf8)
    }

    func passphrase() async throws -> Data {
        calls += 1
        return value
    }
}

/// Multi-passphrase unsealing: ordered, capped, and it only treats a *wrong passphrase* as "try
/// the next one". A structurally broken container must abort on the first candidate instead of
/// burning the whole list and then blaming the passphrase.
final class BackupPassphraseFallbackTests: XCTestCase {
    private let header = ManifestHeader(
        manifestVersion: 1,
        payloadSchema: "io.example.journal",
        payloadSchemaVersion: 1,
        recordCount: 1,
        createdAtMillis: 1_700_000_000_000
    )
    private let record = BackupRecord(id: "r1", createdAtMillis: 1, modifiedAtMillis: 2, body: "{}")

    private func sealed(with passphrase: String) throws -> Data {
        try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: Data(passphrase.utf8)
        )
    }

    // MARK: - Classification

    func testOnlyAWrongPassphraseAsksForTheNextCandidate() {
        XCTAssertTrue(BackupPassphraseFallback.shouldTryNextCandidate(after: BackupFormatError.wrongPassphrase))
        XCTAssertFalse(BackupPassphraseFallback.shouldTryNextCandidate(after: BackupFormatError.badMagic))
        XCTAssertFalse(BackupPassphraseFallback.shouldTryNextCandidate(after: BackupFormatError.unsupportedVersion(9)))
        XCTAssertFalse(BackupPassphraseFallback.shouldTryNextCandidate(after: BackupFormatError.corruptPayload))
        XCTAssertFalse(BackupPassphraseFallback.shouldTryNextCandidate(after: CocoaError(.fileReadCorruptFile)))
    }

    // MARK: - Ordering

    func testCandidatesKeepTheCallerOrderAndDropRepeats() {
        let primary = CountingPassphraseProvider("current")
        let first = CountingPassphraseProvider("old-1")
        let second = CountingPassphraseProvider("old-2")

        let ordered = BackupPassphraseFallback.orderedCandidates(
            primary: primary,
            history: [primary, first, second, first],
            maxAttempts: 4
        )

        XCTAssertEqual(ordered.count, 3)
        XCTAssertTrue(ordered[0] === primary, "the sealing passphrase is always tried first")
        XCTAssertTrue(ordered[1] === first)
        XCTAssertTrue(ordered[2] === second)
    }

    func testCandidateCapTruncatesInsteadOfReordering() {
        let primary = CountingPassphraseProvider("current")
        let history = ["a", "b", "c", "d"].map { CountingPassphraseProvider($0) }

        let ordered = BackupPassphraseFallback.orderedCandidates(
            primary: primary,
            history: history,
            maxAttempts: 3
        )

        XCTAssertEqual(ordered.count, 3)
        XCTAssertTrue(ordered[1] === history[0])
        XCTAssertTrue(ordered[2] === history[1])
    }

    // MARK: - Attempts

    func testTriesCandidatesInOrderUntilOneOpensTheContainer() async throws {
        let container = try sealed(with: "old-2")
        let primary = CountingPassphraseProvider("current")
        let first = CountingPassphraseProvider("old-1")
        let second = CountingPassphraseProvider("old-2")
        let neverTried = CountingPassphraseProvider("old-3")

        let outcome = try await BackupPassphraseFallback.unseal(
            container,
            candidates: [primary, first, second, neverTried]
        )

        XCTAssertEqual(outcome.attempts, 3)
        XCTAssertEqual(outcome.succeededAtIndex, 2)
        XCTAssertEqual(outcome.records, [record])
        XCTAssertEqual(outcome.header, header)
        XCTAssertEqual(primary.calls, 1)
        XCTAssertEqual(second.calls, 1)
        XCTAssertEqual(neverTried.calls, 0, "nothing after the successful candidate may be fetched")
    }

    func testAStructurallyBrokenContainerAbortsOnTheFirstCandidate() async {
        var foreign = Data("SBK1".utf8)
        foreign.append(Data(repeating: 0, count: 64))
        let primary = CountingPassphraseProvider("current")
        let history = [CountingPassphraseProvider("old-1"), CountingPassphraseProvider("old-2")]

        do {
            _ = try await BackupPassphraseFallback.unseal(foreign, candidates: [primary] + history)
            XCTFail("a foreign container must fail")
        } catch {
            guard case BackupFormatError.badMagic = error as? BackupFormatError ?? .corruptPayload else {
                return XCTFail("expected badMagic, got \(error)")
            }
        }
        XCTAssertEqual(primary.calls, 1)
        XCTAssertEqual(history.map(\.calls), [0, 0], "a bad magic is not a passphrase problem")
    }

    func testTruncatedContainerDoesNotConsumeCandidates() async {
        var truncated = Data(BackupContainer.magic)
        truncated.append(Data(repeating: 0, count: 3))
        let candidates = [CountingPassphraseProvider("a"), CountingPassphraseProvider("b")]

        do {
            _ = try await BackupPassphraseFallback.unseal(truncated, candidates: candidates)
            XCTFail("a truncated container must fail")
        } catch {
            // expected
        }
        // The first candidate is fetched (the container checks the header only after a key is in
        // hand, same order as Android), but the structural failure stops the walk right there.
        XCTAssertEqual(candidates.map(\.calls), [1, 0])
    }

    func testExhaustionRethrowsTheContainersOwnWrongPassphrase() async throws {
        let container = try sealed(with: "never-guessed")
        let candidates = [CountingPassphraseProvider("a"), CountingPassphraseProvider("b")]

        do {
            _ = try await BackupPassphraseFallback.unseal(container, candidates: candidates)
            XCTFail("no candidate matches")
        } catch {
            guard case BackupFormatError.wrongPassphrase = error as? BackupFormatError ?? .badMagic else {
                return XCTFail("expected wrongPassphrase, got \(error)")
            }
        }
        XCTAssertEqual(candidates.map(\.calls), [1, 1])
    }

    func testTheAttemptCapBoundsHowManyCandidatesAreTried() async throws {
        let container = try sealed(with: "passphrase-5")
        let candidates = (1...5).map { CountingPassphraseProvider("passphrase-\($0)") }

        do {
            _ = try await BackupPassphraseFallback.unseal(container, candidates: candidates, maxAttempts: 2)
            XCTFail("the right candidate is past the cap")
        } catch {
            // expected
        }
        XCTAssertEqual(candidates.map(\.calls), [1, 1, 0, 0, 0])
    }

    func testZeroMaxAttemptsMeansNoCapButStillTerminates() async throws {
        let container = try sealed(with: "passphrase-3")
        let candidates = (1...3).map { CountingPassphraseProvider("passphrase-\($0)") }

        let outcome = try await BackupPassphraseFallback.unseal(container, candidates: candidates, maxAttempts: 0)

        XCTAssertEqual(outcome.succeededAtIndex, 2)
        XCTAssertEqual(candidates.map(\.calls), [1, 1, 1])
    }

    func testAnEmptyCandidateListIsNotAReportedAsAWrongPassphrase() async {
        do {
            _ = try await BackupPassphraseFallback.unseal(Data(), candidates: [])
            XCTFail("an empty candidate list is a caller bug")
        } catch {
            guard case BackupPassphraseError.noCandidates = error as? BackupPassphraseError ?? .noCandidates else {
                return XCTFail("expected noCandidates, got \(error)")
            }
        }
    }
}
