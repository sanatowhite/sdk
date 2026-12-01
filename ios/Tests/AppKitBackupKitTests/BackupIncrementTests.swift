import XCTest
@testable import AppKitBackupKit

/// Incremental-entry semantics, mirroring Android's `entries/` unit: fingerprints decide what to
/// rewrite, the snapshot's logical time decides what may be pruned, and an entry whose record was
/// deleted locally is never touched.
final class BackupIncrementTests: XCTestCase {
    private func summary(_ id: String, modified: Int64, created: Int64 = 1) -> RecordSummary {
        RecordSummary(id: id, createdAtMillis: created, modifiedAtMillis: modified)
    }

    // MARK: - Fingerprints

    func testRecordFingerprintComparesModificationTimeBecauseBodiesAreNeverLoaded() {
        let before = EntryFingerprint.record(summary("r1", modified: 100))
        let sameMoment = EntryFingerprint.record(summary("r1", modified: 100))
        let later = EntryFingerprint.record(summary("r1", modified: 101))

        XCTAssertTrue(before.matches(sameMoment))
        XCTAssertFalse(before.matches(later), "a newer modifiedAtMillis must count as changed")
        XCTAssertEqual(before.sizeBytes, 0)
        XCTAssertNil(before.contentHash)
    }

    func testContentHashWinsOverAnUnchangedSizeAndMTime() {
        // Same size, same mtime, different bytes: only the hash can tell these apart, which is
        // exactly why it is authoritative when both sides carry one.
        let first = EntryFingerprint(key: "photo.jpg", sizeBytes: 64, modifiedAtMillis: 7, contentHash: "aa")
        let second = EntryFingerprint(key: "photo.jpg", sizeBytes: 64, modifiedAtMillis: 7, contentHash: "bb")
        XCTAssertFalse(first.matches(second))

        let identical = EntryFingerprint(key: "photo.jpg", sizeBytes: 64, modifiedAtMillis: 7, contentHash: "aa")
        XCTAssertTrue(first.matches(identical))
    }

    func testOneSidedHashFallsBackToSizeAndMTimeInsteadOfReportingChange() {
        // A fingerprint store written by an older build has no hash. Treating "no hash" as
        // "changed" would re-upload every media file forever.
        let hashed = EntryFingerprint(key: "photo.jpg", sizeBytes: 64, modifiedAtMillis: 7, contentHash: "aa")
        let plain = EntryFingerprint(key: "photo.jpg", sizeBytes: 64, modifiedAtMillis: 7, contentHash: nil)
        XCTAssertTrue(hashed.matches(plain))

        let moved = EntryFingerprint(key: "photo.jpg", sizeBytes: 64, modifiedAtMillis: 8, contentHash: nil)
        XCTAssertFalse(hashed.matches(moved))
    }

    func testFingerprintsOfDifferentKeysNeverMatch() {
        let a = EntryFingerprint(key: "a.jpg", sizeBytes: 1, modifiedAtMillis: 1)
        let b = EntryFingerprint(key: "b.jpg", sizeBytes: 1, modifiedAtMillis: 1)
        XCTAssertFalse(a.matches(b))
    }

    // MARK: - Plan

    func testPlanUploadsRecordsWithNoEntryYetAndSkipsUnchangedOnes() {
        let local = [summary("1", modified: 500), summary("2", modified: 600)]
        let plan = BackupIncrement.plan(
            local: local,
            uploaded: ["1": EntryFingerprint.record(local[0])],
            remoteEntryKeys: ["1", "2"]
        )

        // "2" has a remote entry but nothing remembers its fingerprint, so it is treated as
        // possibly changed — the safe direction (Android rewrites an entry every time too).
        XCTAssertEqual(plan.toUpload.map(\.id), ["2"])
        XCTAssertEqual(plan.unchanged.map(\.id), ["1"])

        let fresh = BackupIncrement.plan(local: local, uploaded: [:], remoteEntryKeys: [])
        XCTAssertEqual(fresh.toUpload.map(\.id), ["1", "2"], "nothing remembered and nothing remote")
    }

    func testPlanRewritesARecordWhoseModificationTimeMovedOn() {
        let local = [summary("1", modified: 900)]
        let stale = EntryFingerprint.record(summary("1", modified: 500))
        let plan = BackupIncrement.plan(local: local, uploaded: ["1": stale], remoteEntryKeys: ["1"])

        XCTAssertEqual(plan.toUpload.map(\.id), ["1"])
        XCTAssertTrue(plan.unchanged.isEmpty)
    }

    func testPlanNeverPrunesAnEntryWhoseRecordWasDeletedLocally() {
        // Android invariant ③: an orphan entry may be the only surviving copy of a deleted
        // record, so a snapshot must not sweep it away. No tombstones either way.
        let plan = BackupIncrement.plan(
            local: [summary("1", modified: 100)],
            remoteEntryKeys: ["1", "gone"],
            snapshotTimeMillis: 10_000
        )

        XCTAssertEqual(plan.prunableEntryKeys, ["1"])
        XCTAssertEqual(plan.orphanEntryKeys, ["gone"])
        XCTAssertFalse(plan.prunableEntryKeys.contains("gone"))
    }

    func testPlanPrunesOnlyEntriesTheSnapshotActuallyCovers() {
        let local = [summary("old", modified: 100), summary("new", modified: 5_000)]
        let plan = BackupIncrement.plan(
            local: local,
            remoteEntryKeys: ["old", "new"],
            snapshotTimeMillis: 1_000
        )

        XCTAssertEqual(plan.prunableEntryKeys, ["old"], "a record modified after the snapshot is not covered by it")
        XCTAssertTrue(plan.orphanEntryKeys.isEmpty)
    }

    func testPlanPrunesNothingWithoutASnapshot() {
        let plan = BackupIncrement.plan(
            local: [summary("1", modified: 100)],
            remoteEntryKeys: ["1"],
            snapshotTimeMillis: nil
        )
        XCTAssertTrue(plan.prunableEntryKeys.isEmpty)
        XCTAssertTrue(plan.coveredBySnapshot.isEmpty)
    }

    func testEntriesToWriteExcludeRecordsTheSnapshotAlreadyCarries() {
        // "old" predates the snapshot (no entry needed), "new" only exists as an entry.
        let plan = BackupIncrement.plan(
            local: [summary("old", modified: 100), summary("new", modified: 5_000)],
            remoteEntryKeys: [],
            snapshotTimeMillis: 1_000
        )

        XCTAssertEqual(plan.toUpload.map(\.id), ["old", "new"])
        XCTAssertEqual(plan.coveredBySnapshot.map(\.id), ["old"])
        XCTAssertEqual(plan.entriesToWrite.map(\.id), ["new"])
    }
    // MARK: - Object names

    func testEntryNamesRoundTripHostileRecordIds() {
        for recordId in ["1", "a/b", "../../etc/passwd", "日记 2026:01", "id.with.dots"] {
            let objectName = BackupEntryLibrary.objectName(forRecordId: recordId)
            XCTAssertTrue(objectName.hasPrefix(BackupEntryLibrary.namePrefix))
            XCTAssertTrue(objectName.hasSuffix(BackupEntryLibrary.nameSuffix))
            XCTAssertFalse(objectName.contains("/"), "an object name must never look like a path")
            XCTAssertEqual(BackupEntryLibrary.recordId(fromObjectName: objectName), recordId)
        }
    }

    func testEntryNamesNeverLookLikeSnapshots() {
        let entry = BackupEntryLibrary.objectName(forRecordId: "1")
        XCTAssertFalse(BackupOrchestrator.isContainerName(entry))
        XCTAssertTrue(BackupEntryLibrary.isEntryName(entry))
        XCTAssertFalse(BackupEntryLibrary.isEntryName("backup-0000000000001.sbki"))
    }
}
